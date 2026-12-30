import Foundation
import Darwin

/// 只使用 macOS SDK 导出的 libarchive 读取接口。SDK 没有 Swift 模块，按 C ABI
/// 解析固定系统库中的符号，缺失时抛出可呈现的错误。绝不调用按包内路径落盘的 API。
enum ArchiveReader {
    private typealias Handle = OpaquePointer
    private typealias Status = @convention(c) (Handle) -> Int32
    private typealias Text = @convention(c) (Handle) -> UnsafePointer<CChar>?
    private typealias SetText = @convention(c) (Handle, UnsafePointer<CChar>) -> Int32
    private typealias Seek = @convention(c) (Handle, UnsafeMutableRawPointer, Int64, Int32) -> Int64
    private typealias Read = @convention(c) (Handle, UnsafeMutableRawPointer, UnsafeMutablePointer<UnsafeRawPointer?>) -> Int
    private typealias NextAttribute = @convention(c) (
        Handle, UnsafeMutablePointer<UnsafePointer<CChar>?>,
        UnsafeMutablePointer<UnsafeRawPointer?>, UnsafeMutablePointer<Int>
    ) -> Int32
    private static let unavailable = ArchiveError(.external, "系统归档读取功能不可用")
    private static let invalid = ArchiveError(.external, "压缩包损坏或格式与后缀不符")
    private static let blockSize = 64 * 1024

    static func scan(_ fd: Int32, archive: URL, format: ArchiveFormat, password: String? = nil,
                     check: () throws -> Void,
                     compareLiteralFilesIn: URL? = nil,
                     wholeTarEntry: ((String, Bool, Int64?, Bool) throws -> Void)? = nil,
                     create: (ArchiveEntry) throws -> ArchiveOutput.File? = { _ in nil }) throws -> ArchiveIndex {
        try check()
        let zip = format == .zip ? try ZIPDirectory(fd, browsing: true) : nil
        if zip?.isEmpty == true { return ArchiveIndex() }
        let input = zip?.hasComment == true ? zip?.input() : nil
        defer { withExtendedLifetime(input) {} }
        guard let library = dlopen("/usr/lib/libarchive.2.dylib", RTLD_LOCAL | RTLD_NOW) else {
            throw unavailable
        }
        defer { dlclose(library) }
        func symbol<T>(_ name: String) throws -> T {
            guard let address = dlsym(library, name) else { throw unavailable }
            return unsafeBitCast(address, to: T.self)
        }

        let new: @convention(c) () -> Handle? = try symbol("archive_read_new")
        let free: Status = try symbol("archive_read_free")
        let openFD: @convention(c) (Handle, Int32, Int) -> Int32 = try symbol("archive_read_open_fd")
        let next: @convention(c) (Handle, UnsafeMutablePointer<Handle?>) -> Int32 = try symbol("archive_read_next_header")
        let skip: Status = try symbol("archive_read_data_skip")
        let read: @convention(c) (Handle, UnsafeMutableRawPointer, Int) -> Int = try symbol("archive_read_data")
        let filetype: @convention(c) (Handle) -> mode_t = try symbol("archive_entry_filetype")
        let hardlink: Text = try symbol("archive_entry_hardlink")
        let symlink: Text = try symbol("archive_entry_symlink")
        let name: Text = try symbol("archive_entry_pathname")
        let size: @convention(c) (Handle) -> Int64 = try symbol("archive_entry_size")
        let hasSize: Status = try symbol("archive_entry_size_is_set")
        let encrypted: Status = try symbol("archive_entry_is_encrypted")
        let filterCount: Status = try symbol("archive_filter_count")
        let errorText: Text = try symbol("archive_error_string")
        let resetAttributes: Status = try symbol("archive_entry_xattr_reset")
        let nextAttribute: NextAttribute = try symbol("archive_entry_xattr_next")

        guard let reader = new() else { throw unavailable }
        defer { _ = free(reader) }
        func failure() -> ArchiveError {
            guard let text = errorText(reader) else { return invalid }
            return ArchiveError(.external, "读取压缩包失败：\(ArchiveEngineNode.stderrSummary(String(cString: text)))",
                                path: archive.path)
        }
        func enable(_ feature: String) throws {
            let support: Status = try symbol("archive_read_support_" + feature)
            guard support(reader) == 0 else { throw unavailable }
        }

        let singleStream: Bool
        switch format {
        case .zip:
            singleStream = false
            // 中央目录包含 Unix 文件类型；仅看流式本地头会漏掉链接。
            try enable("format_zip_seekable")
        case .tar, .tarGz, .tarBz2, .tarXz:
            singleStream = false
            try enable("format_tar")
            // 默认 mac-ext 会按文件名吞掉任何 ._ 项并将字节附给下一个条目。
            // 先看原始头，再区分普通文件与真正的 AppleDouble 元数据。
            typealias Option = @convention(c) (Handle, UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>?) -> Int32
            let option: Option = try symbol("archive_read_set_format_option")
            guard option(reader, "tar", "mac-ext", nil) == 0 else { throw unavailable }
        case .gzip, .bzip2, .xz:
            singleStream = true
            try enable("format_raw")
            try enable("format_empty")
        }
        switch format {
        case .gzip, .tarGz:
            try enable("filter_gzip")
            if format == .gzip { try enable("filter_compress") }
        case .bzip2, .tarBz2: try enable("filter_bzip2")
        case .xz, .tarXz: try enable("filter_xz")
        case .zip, .tar: break
        }
        if let password, !password.isEmpty {
            let add: SetText = try symbol("archive_read_add_passphrase")
            guard add(reader, password) == 0 else { throw failure() }
        }
        if let input {
            let setSeek: @convention(c) (Handle, Seek) -> Int32 = try symbol("archive_read_set_seek_callback")
            let setRead: @convention(c) (Handle, Read) -> Int32 = try symbol("archive_read_set_read_callback")
            let setData: @convention(c) (Handle, UnsafeMutableRawPointer) -> Int32 = try symbol("archive_read_set_callback_data")
            let open: Status = try symbol("archive_read_open1")
            let seek: Seek = { _, context, offset, origin in
                Unmanaged<ZIPInput>.fromOpaque(context).takeUnretainedValue().seek(offset, from: origin)
            }
            let readBlock: Read = { _, context, block in
                Unmanaged<ZIPInput>.fromOpaque(context).takeUnretainedValue().read(block)
            }
            guard setData(reader, Unmanaged.passUnretained(input).toOpaque()) == 0,
                  setSeek(reader, seek) == 0, setRead(reader, readBlock) == 0,
                  open(reader) == 0 else { throw failure() }
        } else if openFD(reader, fd, blockSize) != 0 { throw failure() }
        // 拒绝伪装成单流的普通文件，也不接受嵌套压缩过滤器。
        let compressed = format != .tar && format != .zip
        guard filterCount(reader) == (compressed ? 2 : 1) else { throw invalid }

        var index = ArchiveIndex()
        var header: Handle?
        var scanBudget: Int64 = 8 * 1024 * 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 16)
        defer { buffer.deallocate() }
        func restoreAttributes(_ header: Handle, to file: ArchiveOutput.File) throws {
            let count = resetAttributes(header)
            guard count >= 0 else { throw invalid }
            // macOS tar 同时写入 SCHILY 和 LIBARCHIVE 两套 PAX 字段。仅在当前头的
            // 生命周期内比较库持有的字节，同名同值只写一次，冲突则拒绝发布。
            var seen: [String: UnsafeRawBufferPointer] = [:]
            for _ in 0..<count {
                try check()
                var key: UnsafePointer<CChar>?
                var value: UnsafeRawPointer?
                var size = 0
                guard nextAttribute(header, &key, &value, &size) == 0,
                      let key, let name = String(validatingCString: key), !name.isEmpty,
                      size >= 0, size == 0 || value != nil else { throw invalid }
                let bytes = UnsafeRawBufferPointer(start: value, count: size)
                if let previous = seen[name] {
                    guard previous.elementsEqual(bytes) else {
                        throw ArchiveError(.external, "归档内存在冲突的扩展属性")
                    }
                    continue
                }
                try file.restoreAttribute(name, bytes: bytes)
                seen[name] = bytes
            }
        }
        func drainEntry(comparing source: URL? = nil, prefix: Int = 0) throws {
            let mismatch = ArchiveError(.external, "压缩包内容与源文件不一致，未创建归档", path: source?.path)
            let input: FileHandle?
            if let source {
                let original = try ArchiveBrowser.openFile(source)
                input = FileHandle(fileDescriptor: original, closeOnDealloc: true)
                _ = try ArchiveIdentity(original)
            } else { input = nil }
            defer { try? input?.close() }
            func compare(_ count: Int) throws {
                guard let input else { return }
                guard let data = try input.read(upToCount: count), data.count == count,
                      data.elementsEqual(UnsafeRawBufferPointer(start: buffer, count: count)) else { throw mismatch }
            }
            if prefix > 0 { try compare(prefix) }
            while true {
                try check()
                let n = read(reader, buffer, blockSize)
                guard n >= 0 else { throw failure() }
                if n == 0 {
                    if let input, let extra = try input.read(upToCount: 1), !extra.isEmpty { throw mismatch }
                    return
                }
                try compare(n)
            }
        }
        while true {
            try check()
            let status = next(reader, &header)
            if status == 1 { // ARCHIVE_EOF
                if singleStream && index.entries.isEmpty {
                    let path = ArchiveFormat.singleStreamOutputName(for: archive)
                    if let entry = try index.append(path, directory: false, size: 0, encrypted: false) {
                        try create(entry)?.finish()
                    }
                }
                break
            }
            guard status == 0, let header else { throw failure() }
            let kind = filetype(header)
            if wholeTarEntry == nil && ((kind != S_IFREG && kind != S_IFDIR)
                || hardlink(header) != nil || symlink(header) != nil) {
                throw ArchiveError(.external, "压缩包包含链接或特殊文件，无法安全提取")
            }
            let path: String
            if singleStream {
                path = ArchiveFormat.singleStreamOutputName(for: archive)
            } else {
                guard let bytes = name(header), let decoded = String(validatingCString: bytes) else {
                    throw ArchiveError(.external, "无法识别包内文件名编码")
                }
                path = decoded
            }
            let length = hasSize(header) == 0 ? nil : size(header)
            var prefix = 0
            if !singleStream, format != .zip, kind == S_IFREG, hardlink(header) == nil,
               TarInputs.isSidecarName(path), (length ?? 0) >= 26 {
                prefix = read(reader, buffer, 26)
                guard prefix == 26 else { throw failure() }
                let magic = buffer.load(as: UInt32.self).bigEndian
                let version = buffer.load(fromByteOffset: 4, as: UInt32.self).bigEndian
                let records = Int64(buffer.load(fromByteOffset: 24, as: UInt16.self).bigEndian)
                if magic == 0x00051607, version == 0x00020000, records > 0,
                   let length, 26 + records * 12 <= length {
                    try wholeTarEntry?(path, false, length, true)
                    if compressed {
                        if wholeTarEntry == nil {
                            guard length <= scanBudget else { throw ArchiveBrowser.tooLarge }
                            scanBudget -= length
                        }
                        try drainEntry()
                    } else if skip(reader) != 0 {
                        throw failure()
                    }
                    continue
                }
            }
            if let wholeTarEntry {
                // 整包保留系统 tar 的链接、权限和扩展属性。只逐项核对实际产物，无浏览索引。
                try wholeTarEntry(path, kind == S_IFDIR, kind == S_IFREG && hardlink(header) == nil ? length : nil, false)
                if let parent = compareLiteralFilesIn, kind == S_IFREG, hardlink(header) == nil,
                   TarInputs.isSidecarName(path) {
                    guard path.utf8.first != 47,
                          !path.utf8.split(separator: 47).contains(where: { $0.elementsEqual("..".utf8) }) else {
                        throw invalid
                    }
                    try drainEntry(comparing: parent.appendingPathComponent(path, isDirectory: false), prefix: prefix)
                } else if compressed && kind == S_IFREG {
                    try drainEntry()
                } else if skip(reader) != 0 { throw failure() }
                continue
            }
            guard (length ?? 0) >= 0, kind != S_IFDIR || (length ?? 0) == 0 else { throw invalid }
            let entry = try index.append(path, directory: kind == S_IFDIR, size: length, encrypted: encrypted(header) != 0)
            let destination = try entry.flatMap(create)
            if destination == nil {
                // 浏览单流不解开内容。ZIP 与未压缩 tar 可直接定位下一条。
                if singleStream { break }
                if !compressed || kind == S_IFDIR {
                    guard skip(reader) == 0 else { throw failure() }
                    continue
                }
            }

            // 压缩 tar 定位下一条需要依次解码。分块跳过未选内容，同样受预算和取消约束。
            if let length, length > scanBudget { throw ArchiveBrowser.tooLarge }
            var received = Int64(prefix)
            scanBudget -= received
            if prefix > 0 { try destination?.append(buffer, count: prefix) }
            while true {
                try check()
                let count = read(reader, buffer, blockSize)
                guard count >= 0 else { throw failure() }
                if count == 0 { break }
                received += Int64(count)
                scanBudget -= Int64(count)
                guard scanBudget >= 0, received <= (length ?? Int64.max) else { throw ArchiveBrowser.tooLarge }
                try destination?.append(buffer, count: count)
            }
            if let length, received != length { throw invalid }
            if let destination, !singleStream, format != .zip {
                try restoreAttributes(header, to: destination)
            }
            try destination?.finish()
        }
        return index
    }
}
