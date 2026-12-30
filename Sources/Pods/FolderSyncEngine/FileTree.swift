import CryptoKit
import Darwin
import Foundation

extension FolderSyncError {
    static func system(_ path: String, _ code: Int32 = errno) -> Self {
        Self(code == EINTR || code == EAGAIN ? .transient : .external,
             String(cString: strerror(code)), path: path, reason: .system(code))
    }

    static func changed(_ path: String, writeState: WriteState = .notWritten) -> Self {
        Self(.external, "比较后路径或内容已改变，请重新比较", path: path, reason: .changed, writeState: writeState)
    }
}

struct FileID: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
    let generation: UInt32

    init(_ s: stat) {
        device = s.st_dev
        inode = s.st_ino
        generation = s.st_gen
    }
}

/// 秒以下的时间戳保留原精度。Date 只用于展示。
struct Record: Sendable {
    let info: stat
    var digest: SHA256.Digest?
    var id: FileID { FileID(info) }
    var kind: FolderSyncItem.Kind {
        switch info.st_mode & S_IFMT {
        case S_IFDIR: .directory
        case S_IFREG: .file
        case S_IFLNK: .symlink
        default: .other
        }
    }
    var item: FolderSyncItem {
        let m = info.st_mtimespec
        return FolderSyncItem(kind: kind, size: kind == .file ? info.st_size : 0,
                              modified: Date(timeIntervalSince1970: Double(m.tv_sec) + Double(m.tv_nsec) / 1e9))
    }

    func matches(_ current: Record?, afterRename: Bool = false) -> Bool {
        guard let current, id == current.id else { return false }
        let now = current.info
        return info.st_mode == now.st_mode && info.st_size == now.st_size &&
            info.st_uid == now.st_uid && info.st_gid == now.st_gid &&
            info.st_nlink == now.st_nlink && info.st_flags == now.st_flags &&
            info.st_mtimespec.tv_sec == now.st_mtimespec.tv_sec &&
            info.st_mtimespec.tv_nsec == now.st_mtimespec.tv_nsec &&
            (afterRename || (info.st_ctimespec.tv_sec == now.st_ctimespec.tv_sec &&
                             info.st_ctimespec.tv_nsec == now.st_ctimespec.tv_nsec))
    }
}

struct Snapshot: Sendable {
    let left: [String: Record]
    let right: [String: Record]
}

/// 只通过目录描述符操作叶子，绝不把调用者传来的选择键拼成系统路径。
final class Handle {
    static let chunkSize = 512 * 1024
    let fd: Int32
    var createdDirectory: DirectoryStamp?

    init(_ fd: Int32, path: String) throws {
        guard fd >= 0 else { throw FolderSyncError.system(path) }
        self.fd = fd
    }

    deinit { close(fd) }

    func record(_ path: String) throws -> Record {
        var s = stat()
        guard fstat(fd, &s) == 0 else { throw FolderSyncError.system(path) }
        return Record(info: s)
    }

    func lookup(_ name: String) throws -> Record? {
        var s = stat()
        if fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0 { return Record(info: s) }
        if errno == ENOENT { return nil }
        throw FolderSyncError.system(name)
    }

    func file(_ name: String, expecting record: Record) throws -> Handle {
        guard record.kind == .file, record.matches(try lookup(name)) else {
            throw FolderSyncError.changed(name)
        }
        let file = try Handle(openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK), path: name)
        guard record.matches(try file.record(name)) else { throw FolderSyncError.changed(name) }
        return file
    }

    func names(_ path: String) throws -> Set<String> {
        let duplicate = dup(fd)
        guard duplicate >= 0 else { throw FolderSyncError.system(path) }
        guard let stream = fdopendir(duplicate) else {
            let error = FolderSyncError.system(path)
            close(duplicate)
            throw error
        }
        defer { closedir(stream) }
        var names = Set<String>()
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw FolderSyncError.system(path) }
                return names
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(validating: $0.prefix(length), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            guard let name, !name.isEmpty, !name.utf8.contains(47), !name.utf8.contains(0),
                  names.insert(name).inserted else {
                throw FolderSyncError(.external, "文件名无法唯一识别", path: path, reason: .ambiguousName)
            }
        }
    }

    /// 从当前位置读到 EOF。比较、执行用同一个分块校验过程，复制时同步写入私有暂存文件。
    func digest(_ path: String, expected: Record, copyTo target: Handle? = nil, afterExchange: Bool = false,
                advance: (Int64) -> Void = { _ in }) throws -> SHA256.Digest {
        var hash = SHA256()
        var count: Int64 = 0
        let capacity = Self.chunkSize
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            // 交换已让新内容对外可见，必须完成双方校验并决定旧文件去留。
            if !afterExchange { try Task.checkCancellation() }
            let n = read(fd, buffer.baseAddress, capacity)
            if n == 0 { break }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw FolderSyncError.system(path) }
            count += Int64(n)
            guard count <= expected.info.st_size else { throw FolderSyncError.changed(path) }
            hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<n]))
            if let target {
                var offset = 0
                while offset < n {
                    try Task.checkCancellation()
                    let written = write(target.fd, buffer.baseAddress! + offset, n - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw FolderSyncError.system(path) }
                    offset += written
                }
            }
            advance(Int64(n))
        }
        guard count == expected.info.st_size, expected.matches(try record(path)) else {
            throw FolderSyncError.changed(path)
        }
        return hash.finalize()
    }
}

final class FileTree {
    let path: String
    private let root: Handle
    let rootID: FileID
    var records: [String: Record]
    var createdDirectories: [String: DirectoryStamp] = [:]

    init(_ url: URL, snapshot: [String: Record] = [:]) throws {
        let raw = url.path(percentEncoded: false)
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost",
              raw.hasPrefix("/"), !raw.utf8.contains(0), !url.path().lowercased().contains("%2f"),
              !raw.utf8.split(separator: 47).contains(where: { $0.elementsEqual("..".utf8) || $0.elementsEqual(".".utf8) })
        else { throw FolderSyncError(.logic, "请选择本地文件夹", path: raw, reason: .nonLocalFolder) }
        // macOS 的两个系统别名。用户提供的路径其余部分一律禁止经过软链接。
        path = raw.hasPrefix("/var/") || raw.hasPrefix("/tmp/") ? "/private" + raw : raw
        root = try Handle(open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC), path: path)
        let info = try root.record(path)
        rootID = info.id
        if let previous = snapshot[""] {
            guard previous.id == rootID else { throw FolderSyncError.changed(path) }
            records = snapshot
        } else {
            records = ["": info]
        }
    }

    /// 不能只比路径前缀，大小写、卷别名、同一 inode 都可能绕过文本比较。
    func containsRoot(of other: FileTree) throws -> Bool {
        var cursor = other.root
        var seen = Set<FileID>()
        while true {
            let id = try cursor.record(other.path).id
            if id == rootID { return true }
            guard seen.insert(id).inserted else { break }
            cursor = try Handle(openat(cursor.fd, "..", O_SEARCH | O_NOFOLLOW | O_CLOEXEC), path: other.path)
        }
        return false
    }

    func directory(_ relative: String) throws -> Handle {
        // 独立从根重新打开，既不沿用旧路径，也不沿用已经移走的目录。
        let current = try Handle(open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC), path: path)
        guard try current.record(path).id == rootID else { throw FolderSyncError.changed(path) }
        if relative.isEmpty { return current }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_CLOEXEC
        let dir = try Handle(openat(current.fd, relative, flags), path: relative)
        guard let expected = records[relative], expected.kind == .directory,
              try dir.record(relative).id == expected.id else { throw FolderSyncError.changed(relative) }
        dir.createdDirectory = createdDirectories[relative]
        return dir
    }
}

func validateRoots(_ left: FileTree, _ right: FileTree) throws {
    func contains(_ tree: FileTree, _ other: FileTree, reading side: FolderSyncSide) throws -> Bool {
        do { return try tree.containsRoot(of: other) }
        catch var error as FolderSyncError {
            error.side = side
            throw error
        }
    }
    if try contains(left, right, reading: .right) || contains(right, left, reading: .left) {
        throw FolderSyncError(.logic, "两个文件夹不能相同或互相包含", reason: .overlappingRoots)
    }
}
