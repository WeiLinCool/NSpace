import Darwin
import Foundation

/// 用户所选目录是唯一写入根。所有创建、发布和清理都相对于已打开的目录描述符。
final class ArchiveOutput {
    enum Purpose: String { case selection, extract, archive, verify }

    let directory: URL
    private let parentPath: String
    private let parent: Int32
    private let flags: Int32
    private let staging: String
    let root: Int32
    var url: URL { directory.appendingPathComponent(staging, isDirectory: true) }
    private var published = false
    private var made = Set<String>()
    private var remaining: Int64

    init(directory: URL, maxBytes: Int64 = .max, purpose: Purpose = .selection) throws {
        self.directory = directory
        remaining = maxBytes
        staging = ".nspace-\(purpose.rawValue)-\(UUID().uuidString)"
        // 选取提取拒绝目标任意层级链接（/var 和 /tmp 除外），整包仍允许系统已解析的别名。
        var path = directory.path
        guard directory.isFileURL, directory.host?.isEmpty != false,
              path.hasPrefix("/"), !path.utf8.contains(0),
              purpose != .selection || !path.utf8.split(separator: 47).contains(where: { $0.elementsEqual("..".utf8) }) else {
            throw ArchiveError(.logic, "请选择本地目标目录")
        }
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") || path == "/tmp" || path == "/var" {
            path = "/private" + path
        }
        parentPath = path
        flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (purpose == .selection ? O_NOFOLLOW_ANY : 0)
        parent = open(path, flags)
        guard parent >= 0 else { throw Self.failure("无法打开目标目录，请选择已有的非链接目录") }
        guard mkdirat(parent, staging, 0o700) == 0 else {
            let error = Self.failure("无法创建暂存目录")
            close(parent)
            throw error
        }
        root = openat(parent, staging, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else {
            let error = Self.failure("无法打开暂存目录")
            unlinkat(parent, staging, AT_REMOVEDIR)
            close(parent)
            throw error
        }
    }

    deinit {
        if !published && ownsStaging {
            removefileat(parent, staging, nil, removefile_flags_t(REMOVEFILE_RECURSIVE))
        }
        close(root)
        close(parent)
    }

    private var ownsStaging: Bool {
        var before = stat(), now = stat()
        return fstat(root, &before) == 0 && fstatat(parent, staging, &now, AT_SYMLINK_NOFOLLOW) == 0
            && now.st_dev == before.st_dev && now.st_ino == before.st_ino
    }

    func create(_ entry: ArchiveEntry) throws -> File? {
        var current = root
        defer { if current != root { close(current) } }
        let folder = entry.isDirectory ? entry.path : entry.parentPath
        var prefix = ""
        for part in folder.utf8.split(separator: 47) {
            let name = String(decoding: part, as: UTF8.self)
            prefix = prefix.isEmpty ? name : prefix + "/" + name
            if made.insert(prefix).inserted && mkdirat(current, name, 0o700) != 0 {
                throw Self.failure("无法新建目录 \(name)")
            }
            let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Self.failure("无法打开目录 \(name)") }
            if current != root { close(current) }
            current = next
        }
        if entry.isDirectory { return nil }
        let fd = openat(current, entry.name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.failure("无法新建文件 \(entry.name)") }
        return File(fd: fd, owner: self)
    }

    final class File {
        private var fd: Int32
        private let owner: ArchiveOutput

        init(fd: Int32, owner: ArchiveOutput) {
            self.fd = fd
            self.owner = owner
        }

        deinit { if fd >= 0 { close(fd) } }

        /// 仅写入刚创建的普通文件描述符。保留用户属性，不接受系统信任记录、
        /// ACL 或权限标记，也不根据归档恢复属主、setuid/setgid 或文件标志。
        func restoreAttribute(_ name: String, bytes: UnsafeRawBufferPointer) throws {
            let key = name.lowercased()
            if key.hasPrefix("com.apple.") {
                guard name == "com.apple.FinderInfo" || name == "com.apple.ResourceFork"
                    || name.hasPrefix("com.apple.metadata:") else { return }
            } else if key.hasPrefix("security.") || key.hasPrefix("system.") || key.hasPrefix("trusted.") {
                return
            }
            guard bytes.count <= owner.remaining else { throw ArchiveBrowser.tooLarge }
            owner.remaining -= Int64(bytes.count)
            guard fsetxattr(fd, name, bytes.baseAddress, bytes.count, 0, XATTR_CREATE) == 0 else {
                throw ArchiveOutput.failure("无法保存扩展属性 \(name)")
            }
        }

        func finish() throws {
            let result = close(fd)
            fd = -1
            guard result == 0 else { throw ArchiveOutput.failure("保存解压文件失败") }
        }

        func append(_ bytes: UnsafeRawPointer, count: Int) throws {
            guard count <= owner.remaining else { throw ArchiveBrowser.tooLarge }
            owner.remaining -= Int64(count)
            var offset = 0
            while offset < count {
                let written = Darwin.write(fd, bytes.advanced(by: offset), count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw ArchiveOutput.failure("写入解压文件失败") }
                offset += written
            }
        }
    }

    func publish(stem: String, check: () throws -> Void) throws -> URL {
        let invalid = stem.isEmpty || stem.hasPrefix(".") || stem.utf8.count > 240
            || stem.utf8.contains(47) || stem.utf8.contains(0)
        return try publish(child: nil, base: invalid ? "Archive" : stem, check: check)
    }

    /// child 为 nil 时发布整个目录，否则发布其中一个顶层条目。编号以排他 rename 的结果为准，
    /// 即使目标是悬空链接或在检查后才创建，也不覆盖它。
    func publish(child: String?, base: String, ext: String = "",
                 check: () throws -> Void = Task.checkCancellation) throws -> URL {
        let source = child == nil ? parent : root
        let original = child ?? staging
        for number in 1...10_000 {
            try check()
            try validateLocation()
            let stem = number == 1 ? base : "\(base) \(number)"
            let name = ext.isEmpty ? stem : "\(stem).\(ext)"
            if renameatx_np(source, original, parent, name, UInt32(RENAME_EXCL)) == 0 {
                if child == nil { published = true }
                return directory.appendingPathComponent(name)
            }
            guard errno == EEXIST else { throw Self.failure("无法安全保存 \(name)") }
        }
        throw ArchiveError(.external, "目标目录中同名文件过多")
    }

    func validateLocation() throws {
        // 已打开的目录即使被移走也仍可写入。不能把新结果报给复用旧路径的另一目录。
        let current = open(parentPath, flags)
        defer { if current >= 0 { close(current) } }
        var expected = stat(), actual = stat()
        guard ownsStaging, current >= 0, fstat(parent, &expected) == 0, fstat(current, &actual) == 0,
              expected.st_dev == actual.st_dev, expected.st_ino == actual.st_ino else {
            throw ArchiveError(.external, "目标目录已更改，请重新选择")
        }
    }

    private static func failure(_ message: String) -> ArchiveError {
        ArchiveError(.external, "\(message)（\(String(cString: strerror(errno)))）")
    }
}
