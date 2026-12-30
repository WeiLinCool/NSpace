import Darwin
import Foundation

/// 在有界的尾部窗口内找出真正的目录末尾。注释是任意字节，可能包含另一个 EOCD 签名。
struct ZIPDirectory {
    private static let invalid = ArchiveError(.external, "ZIP 中央目录损坏或不支持分卷压缩包")
    private static let signature = Data([80, 75, 5, 6])
    private let fd: Int32
    private let offset: Int64
    private let end: Int64
    private let count: Int64
    private let commentOffset: Int64
    private let ambiguousComment: Bool
    let hasComment: Bool
    var isEmpty: Bool { count == 0 }

    init(_ fd: Int32, browsing: Bool) throws {
        self.fd = fd
        let size = try ArchiveIdentity(fd).size
        guard size >= 22 else { throw Self.invalid }
        let start = max(0, size - 22 - 65_535 - 20)
        let tail = try Self.read(fd, at: start, count: Int(size - start))
        var failure = Self.invalid
        var limit = tail.count - 18
        while let match = tail.range(of: Self.signature, options: .backwards, in: 0..<limit) {
            let i = match.lowerBound
            limit = i
            guard tail.u16(i + 20) == tail.count - i - 22, tail.u32(i + 4) == 0,
                  tail.u16(i + 8) == tail.u16(i + 10) else { continue }
            var entries = UInt64(tail.u16(i + 10))
            var bytes = UInt64(tail.u32(i + 12))
            var position = UInt64(tail.u32(i + 16))
            var directoryEnd = UInt64(start) + UInt64(i)
            if i >= 20, tail.u32(i - 20) == 0x07064b50 {
                let location = tail.u64(i - 12)
                guard directoryEnd >= 76, location <= directoryEnd - 76 else { continue }
                let record = try Self.read(fd, at: Int64(location), count: 56)
                guard record.u32(0) == 0x06064b50, record.u64(16) == 0,
                      record.u64(24) == record.u64(32) else { continue }
                entries = record.u64(32)
                bytes = record.u64(40)
                position = record.u64(48)
                directoryEnd = location
            }
            if browsing && (entries > ArchiveIndex.entryLimit || bytes > 32 * 1024 * 1024) {
                failure = ArchiveIndex.overLimit
                continue
            }
            guard bytes <= directoryEnd, position == directoryEnd - bytes,
                  entries <= bytes / 46, entries != 0 || directoryEnd == 0 else { continue }
            offset = Int64(position)
            end = Int64(directoryEnd)
            count = Int64(entries)
            commentOffset = start + Int64(i + 22)
            hasComment = commentOffset < size
            ambiguousComment = tail.range(of: Self.signature, in: (i + 22)..<tail.count) != nil
            return
        }
        throw failure
    }

    /// 整包解压不载入整个中央目录，也不用浏览的 10 万条限制。
    func forEachPath(_ visit: (String, Bool, Int64?) throws -> Void) throws {
        var cursor = offset
        for _ in 0..<count {
            try Task.checkCancellation()
            guard end - cursor >= 46 else { throw Self.invalid }
            let header = try Self.read(fd, at: cursor, count: 46)
            let length = Int(header.u16(28))
            let extra = Int(header.u16(30)) + Int(header.u16(32))
            guard header.u32(0) == 0x02014b50, length > 0,
                  end - cursor >= 46 + length + extra else { throw Self.invalid }
            let raw = try Self.read(fd, at: cursor + 46, count: length)
            guard let name = String(data: raw, encoding: .utf8) else {
                throw ArchiveError(.external, "无法无损识别 ZIP 文件名编码")
            }
            let size = header.u32(24)
            try visit(name, raw.last == 47, size == .max ? nil : Int64(size))
            cursor += Int64(46 + length + extra)
        }
        guard cursor == end else { throw Self.invalid }
    }

    /// Info-ZIP 自己会将注释内的签名认成尾记录。只有这种归档需要临时无注释副本。
    /// 临时文件立即取消目录项，任何退出路径都由关闭句柄回收。
    func unzipInput(original: FileHandle, in directory: URL) throws -> FileHandle {
        guard ambiguousComment else { return original }
        var template = Array((directory.path + "/.nspace-zip-XXXXXX").utf8CString)
        let output = mkstemp(&template)
        guard output >= 0 else { throw ArchiveError(.external, "无法创建 ZIP 临时副本") }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        guard unlink(template) == 0 else { throw ArchiveError(.external, "无法保护 ZIP 临时副本") }
        var cursor: Int64 = 0
        while cursor < commentOffset - 2 {
            try Task.checkCancellation()
            let size = Int(min(256 * 1024, commentOffset - 2 - cursor))
            try handle.write(contentsOf: Self.read(fd, at: cursor, count: size))
            cursor += Int64(size)
        }
        try handle.write(contentsOf: Data([0, 0]))
        try handle.seek(toOffset: 0)
        return handle
    }

    /// libarchive 的 seekable 读取器只检查很短的尾部。用虚拟 EOF 隐去注释，
    /// 读取仍按需从同一 fd 取块，浏览超长注释不复制整个包。
    func input() -> ZIPInput { ZIPInput(fd: fd, length: commentOffset) }

    private static func read(_ fd: Int32, at offset: Int64, count: Int) throws -> Data {
        var data = Data(count: count)
        guard data.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, count, offset) }) == count else {
            throw invalid
        }
        return data
    }
}

private extension Data {
    func u16(_ i: Int) -> UInt16 { UInt16(littleEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt16.self) }) }
    func u32(_ i: Int) -> UInt32 { UInt32(littleEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt32.self) }) }
    func u64(_ i: Int) -> UInt64 { UInt64(littleEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt64.self) }) }
}

final class ZIPInput {
    private let fd: Int32
    private let length: Int64
    private var position: Int64 = 0
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: 65_536, alignment: 16)

    init(fd: Int32, length: Int64) {
        self.fd = fd
        self.length = length
    }

    deinit { buffer.deallocate() }

    func seek(_ offset: Int64, from whence: Int32) -> Int64 {
        let base = whence == SEEK_END ? length : whence == SEEK_CUR ? position : 0
        let (next, overflow) = base.addingReportingOverflow(offset)
        guard !overflow, next >= 0, next <= length else { return -1 }
        position = next
        return next
    }

    func read(_ block: UnsafeMutablePointer<UnsafeRawPointer?>) -> Int {
        let count = Int(min(65_536, length - position))
        if count == 0 { return 0 }
        let n = pread(fd, buffer, count, position)
        guard n > 0 else { return -1 }
        let start = min(n, max(0, Int(length - position - 2)))
        if start < n { memset(buffer.advanced(by: start), 0, n - start) }
        position += Int64(n)
        block.pointee = UnsafeRawPointer(buffer)
        return n
    }
}
