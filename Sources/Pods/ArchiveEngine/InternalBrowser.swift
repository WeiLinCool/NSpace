import Foundation
import Darwin

/// 浏览和提取分别打开一次包，比较所打开的实际文件，避免沿用已过期的 UI 选择。
struct ArchiveIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let modified: timespec
    let changed: timespec

    init(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ArchiveError(.external, "压缩包必须是普通文件")
        }
        self.init(info)
    }

    private init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    /// 共享校验只接收 URL。用已打开的文件身份夹住路径校验，之后仍从该 fd 解码。
    func validateOpened(_ fd: Int32, at url: URL, using validate: (@Sendable (URL) throws -> Void)?) throws {
        guard let validate else { return }
        func matchesPath() -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && ArchiveIdentity(info) == self
        }
        guard matchesPath() else { throw ArchiveBrowser.changed }
        try validate(url)
        guard matchesPath(), try ArchiveIdentity(fd) == self else { throw ArchiveBrowser.changed }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
            && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
            && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}

enum ArchiveBrowser {
    static func list(_ archive: URL) async throws -> ArchiveListing {
        guard ArchiveEngineNode.canBrowse(archive), let format = ArchiveFormat.detect(archive) else {
            throw ArchiveError(.logic, "无法识别的本地归档格式", path: archive.path)
        }
        return try await background { check in
            let source = try openFile(archive)
            defer { close(source) }
            let identity = try ArchiveIdentity(source)
            let index = try ArchiveReader.scan(source, archive: archive, format: format, check: check)
            let children = Dictionary(grouping: index.entries, by: \.parentPath)
            try check()
            guard try ArchiveIdentity(source) == identity else { throw changed }
            return ArchiveListing(archive: archive, format: format, entries: index.entries,
                                  childrenByParent: children, sourceIdentity: identity)
        }
    }

    static func extract(_ paths: [String], from listing: ArchiveListing, to directory: URL,
                        password: String?, maxBytes: Int64) async throws -> URL {
        guard !paths.isEmpty, maxBytes >= 0, password?.utf8.contains(0) != true else {
            throw ArchiveError(.logic, "请选择包内条目并检查解压参数")
        }
        return try await background { check in
            let source = try openFile(listing.archive)
            defer { close(source) }
            guard try ArchiveIdentity(source) == listing.sourceIdentity else { throw changed }

            var pending = Set(paths)
            var selected = Set<String>()
            let limit = min(maxBytes, 2_147_483_648)
            var remaining = limit
            // 索引保证父目录先于子项；同时选中父项和子项只写一份。
            for entry in listing.entries {
                try check()
                if pending.remove(entry.path) != nil || selected.contains(entry.parentPath) {
                    selected.insert(entry.path)
                    remaining -= entry.size ?? 0
                    guard remaining >= 0 else { throw tooLarge }
                }
            }
            guard pending.isEmpty else { throw ArchiveError(.logic, "选中路径不在压缩包目录中") }

            let output = try ArchiveOutput(directory: directory, maxBytes: limit)
            let index = try ArchiveReader.scan(source, archive: listing.archive, format: listing.format,
                                               password: password, check: check, create: { entry in
                guard selected.contains(entry.path) else { return nil }
                return try output.create(entry)
            })
            if listing.format == .gzip || listing.format == .tarGz {
                // tar 另计头部与对齐块，内容预算仍在 scan 内执行。
                let budget: Int64 = listing.format == .gzip ? limit : 9 * 1024 * 1024 * 1024
                try GzipIntegrity.verify(source, limit: budget, check: check)
            }
            let current = try openFile(listing.archive)
            defer { close(current) }
            guard try ArchiveIdentity(source) == listing.sourceIdentity,
                  try ArchiveIdentity(current) == listing.sourceIdentity,
                  index.entries == listing.entries else { throw changed }
            let stem = ArchiveEngineNode.archiveStemName(listing.archive, format: listing.format)
            return try output.publish(stem: stem, check: check)
        }
    }

    static let changed = ArchiveError(.external, "压缩包已更改，请重新浏览")
    static let tooLarge = ArchiveError(.external, "解压内容超过本次允许的大小")

    static func openFile(_ archive: URL) throws -> Int32 {
        guard !archive.path.utf8.contains(0) else {
            throw ArchiveError(.logic, "请选择本地压缩包")
        }
        let fd = open(archive.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ArchiveError(.external, "无法打开压缩包", path: archive.path) }
        return fd
    }

    // 系统库为同步 I/O，使用独立队列，逐条目和逐数据块检查取消。
    private static func background<T: Sendable>(
        _ body: @escaping @Sendable (() throws -> Void) throws -> T
    ) async throws -> T {
        let progress = Progress(totalUnitCount: -1)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try body { if progress.isCancelled { throw CancellationError() } }
                    })
                }
            }
        } onCancel: { progress.cancel() }
    }
}

/// 包内路径只用于索引。拒绝歧义、链接和冲突，绝不把未经校验的路径交给文件系统。
struct ArchiveIndex {
    static let entryLimit = 100_000
    private(set) var entries: [ArchiveEntry] = []
    private var nodes: [String: Bool] = [:] // true = directory
    private var explicit = Set<String>()
    private var pathBytes = 0
    private var headerCount = 0

    mutating func append(_ raw: String, directory: Bool, size: Int64?, encrypted: Bool) throws -> ArchiveEntry? {
        headerCount += 1
        guard headerCount <= Self.entryLimit, raw.utf8.count < 1024 else { throw Self.overLimit }
        guard !raw.isEmpty, raw.utf8.first != 47, directory || raw.utf8.last != 47,
              !raw.utf8.contains(where: { $0 < 32 || $0 == 127 || $0 == 92 || $0 == 58 }) else {
            throw Self.invalid
        }
        // 按 UTF-8 字节切分，避免组合字符使 "/" 被当成一个更长的 Character。
        let parts = raw.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
            .filter { $0 != "." }
        if parts.isEmpty && directory { return nil } // tar -C dir . 的根条目
        guard !parts.isEmpty, parts.count <= 64, parts.allSatisfy({ $0 != ".." && $0.utf8.count <= 255 }) else {
            throw Self.invalid
        }
        var parent = ""
        var leaf: ArchiveEntry?
        for (i, name) in parts.enumerated() {
            let last = i == parts.count - 1
            let path = parent.isEmpty ? name : parent + "/" + name
            let folder = !last || directory
            let entry = ArchiveEntry(path: path, name: name, parentPath: parent, isDirectory: folder,
                                     size: folder ? nil : size, isEncrypted: last && encrypted)
            if last && !explicit.insert(path).inserted { throw Self.invalid }
            if let previous = nodes[path] {
                guard previous && folder else { throw Self.invalid }
            } else {
                pathBytes += path.utf8.count
                guard entries.count < Self.entryLimit, pathBytes <= 16 * 1024 * 1024 else { throw Self.overLimit }
                entries.append(entry)
                nodes[path] = folder
            }
            if last { leaf = entry }
            parent = path
        }
        return leaf
    }

    static let invalid = ArchiveError(.external, "压缩包中有不安全、重复或冲突的路径")
    static let overLimit = ArchiveError(.external, "压缩包目录过大，无法安全浏览")
}
