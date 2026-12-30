import Darwin
import Foundation

/// 暂存名绑定实际对象。交换前指向新文件，交换后可能指向旧文件。
/// 跨进程重比也能识别，无需给原件写属性。此标记只用于预览，不是删除授权。
struct Staging {
    private static let prefix = ".nspace-sync-"
    private(set) var name = prefix + UUID().uuidString
    private var identity: FileID?

    private static func token(_ id: FileID) -> String {
        "\(id.inode)-\(id.generation)"
    }

    static func matches(_ name: String, _ item: Record?) -> Bool {
        guard let item, name.hasPrefix(prefix) else { return false }
        let parts = name.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), UUID(uuidString: String(parts[0])) != nil else { return false }
        return parts.dropFirst().contains(Substring(token(item.id)))
    }

    /// 在写入任何内容前固定名称。排他改名，失败时仍清理原来的空暂存项。
    @discardableResult
    mutating func bind(_ created: Record, in directory: Handle, replacing old: Record? = nil) throws -> Record {
        identity = created.id
        let bound = name + "." + Self.token(created.id) + (old.map { "." + Self.token($0.id) } ?? "")
        try directory.check(name, against: created)
        let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_EXCL)
        guard directory.changeNames({ renameatx_np(directory.fd, name, directory.fd, bound, flags) }) == 0 else {
            throw FolderSyncError.system(name)
        }
        name = bound
        guard let boundItem = try directory.lookup(name), created.matches(boundItem, afterRename: true) else {
            throw FolderSyncError.changed(name)
        }
        return boundItem
    }

    /// 仅在发布前使用。清理错误附着在原来的行错误上，取消也必须带回残留线索。
    func cleanup(after failure: any Error, in directory: Handle, fallback: String, file: Handle? = nil) -> any Error {
        var code: Int32?
        do {
            if let current = try directory.lookup(name) {
                guard current.id == identity else { throw FolderSyncError.changed(name) }
                let flags = current.kind == .directory ? AT_REMOVEDIR : 0
                if directory.changeNames({ unlinkat(directory.fd, name, flags) }) == 0 { return failure }
                code = errno
            } else {
                code = ENOENT
            }
        } catch {
            if let issue = error as? FolderSyncError, case .system(let value) = issue.reason { code = value }
        }

        // 可能是其他写入方移动了暂存项。仅给出描述符指向的核查线索，不追到新路径删除。
        if code == ENOENT, file == nil || (try? file?.record(name).info.st_nlink) == 0 { return failure }
        let current = directory.currentPath
        let candidate = ((current ?? fallback) as NSString).appendingPathComponent(name)
        let path = code == ENOENT ? file?.currentPath ?? candidate : candidate
        let verified = current != nil && identity != nil && (try? directory.lookup(name))?.id == identity
        var issue = failure as? FolderSyncError
            ?? FolderSyncError(.external, "取消时未能清理暂存项", reason: code.map { .system($0) } ?? .changed)
        issue.cleanupIssue = FolderSyncCleanupIssue(path: path, verified: verified, code: code)
        return issue
    }
}

extension Handle {
    var currentPath: String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard let start = bytes.baseAddress, fcntl(fd, F_GETPATH, start) == 0 else { return nil }
            return String(validatingCString: start)
        }
    }
}
