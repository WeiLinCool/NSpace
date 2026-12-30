import Darwin
import Foundation
import SessionStore
import UniformTypeIdentifiers

/// 只保存用户选定的本地路径和当时的类型。搜索串永远不会被当作路径、URL 或命令解析。
struct QuickLaunchItem: Hashable, Sendable {
    enum Kind: String, Sendable { case application, file, folder, workspace }

    let kind: Kind
    let path: String
    let workspaceID: UUID?

    init?(kind: Kind, path: String, workspaceID: UUID? = nil) {
        guard kind == .workspace || workspaceID == nil, let path = Self.normalizedPath(path) else { return nil }
        self.kind = kind
        self.path = path
        self.workspaceID = workspaceID
    }

    private static func normalizedPath(_ path: String) -> String? {
        guard path.utf8.first == 47, !path.utf8.contains(0) else { return nil }
        let parts = path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
        guard !parts.contains(".."), !parts.contains(".") else { return nil }
        return "/" + parts.joined(separator: "/")
    }

    var name: String { path == "/" ? path : (path as NSString).lastPathComponent }
    var url: URL { URL(filePath: path, directoryHint: kind == .file ? .notDirectory : .isDirectory) }

    /// 仅用于刷新后的选中。实际启动还要核对当时展示的完整路径。
    func identifies(_ other: Self) -> Bool {
        if let workspaceID { return workspaceID == other.workspaceID }
        return self == other
    }

    var record: [String: String] {
        var result = ["kind": kind.rawValue, "path": path]
        result["workspaceID"] = workspaceID?.uuidString
        return result
    }

    /// 仅在选取和启动时检查目标。重新构造 URL，避免沿用文件选择器或上次启动缓存的属性。
    /// 卸载中的卷可能长时间阻塞，不能占用主线程。
    @concurrent
    static func inspect(_ url: URL) async throws -> QuickLaunchItem {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              !url.path().lowercased().contains("%2f"),
              let path = normalizedPath(url.path(percentEncoded: false))
        else { throw QuickLaunchError.unsupported }
        // 只展开 macOS 的系统别名。保留用户选择的路径，不把其他软链接解析成可启动项。
        let accessPath = ["/var", "/tmp", "/etc"].contains { path == $0 || path.hasPrefix($0 + "/") }
            ? "/private" + path : path
        let fd = try openTarget(accessPath)
        defer { close(fd) }
        let target = URL(filePath: accessPath, directoryHint: .notDirectory)
        guard let info = try? target.resourceValues(forKeys: [
            .isDirectoryKey, .isRegularFileKey, .isPackageKey, .isApplicationKey,
            .isReadableKey, .isExecutableKey, .isSymbolicLinkKey, .isAliasFileKey
        ]), info.isReadable == true else { throw QuickLaunchError.unavailable }
        guard info.isSymbolicLink != true, info.isAliasFile != true else { throw QuickLaunchError.unsupported }

        let kind: Kind
        if info.isDirectory == true, info.isApplication == true {
            kind = .application
        } else if info.isDirectory == true, info.isPackage != true {
            kind = .folder
        } else {
            // Launch Services 也会把 .command 等交给终端运行。仅允许应用包与普通文稿。
            // 离线卷或 LS 无类型信息时，.contentTypeKey 会令整组属性读取失败，故单独查询。
            let type = try? target.resourceValues(forKeys: [.contentTypeKey]).contentType
            guard info.isRegularFile == true || info.isPackage == true,
                  info.isExecutable != true || info.isDirectory == true,
                  !isRunnable(extension: target.pathExtension, contentType: type)
            else { throw QuickLaunchError.unsupported }
            if info.isRegularFile == true, try hasInterpreter(fd) { throw QuickLaunchError.unsupported }
            kind = .file
        }
        // 读取属性期间目录可能被替换。重新从根核对整个路径和对象身份。
        let current = try openTarget(accessPath)
        defer { close(current) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, fstat(current, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              let item = Self(kind: kind, path: path) else { throw QuickLaunchError.unavailable }
        return item
    }

    private static func openTarget(_ path: String) throws -> Int32 {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY | O_NOFOLLOW_ANY)
        guard fd >= 0 else {
            throw errno == ELOOP ? QuickLaunchError.unsupported : QuickLaunchError.unavailable
        }
        return fd
    }

    // Launch Services 离线时可能只返回 dyn.*，不能依赖其类型继承关系。
    static func isRunnable(extension ext: String, contentType: UTType?) -> Bool {
        let ext = ext.lowercased()
        switch ext {
        case "command", "tool", "sh", "bash", "zsh", "csh", "tcsh", "ksh", "fish", "terminal",
             "workflow", "scpt", "scptd", "applescript", "jxa", "js", "mjs", "cjs",
             "py", "pyw", "py3", "rb", "pl", "php", "lua", "tcl", "ps1", "bat", "cmd":
            return true
        default:
            return [contentType, UTType(filenameExtension: ext)].compactMap { $0 }.contains {
                $0.conforms(to: .executable) || $0.conforms(to: .script)
            }
        }
    }

    private static func hasInterpreter(_ fd: Int32) throws -> Bool {
        var header = [UInt8](repeating: 0, count: 64)
        let count = header.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count >= 0 else { throw QuickLaunchError.unavailable }
        guard count >= 3, header.starts(with: "#!".utf8) else { return false }
        return header.prefix(count).dropFirst(2).drop { $0 == 32 || $0 == 9 }.first == 47
    }
}

enum QuickLaunchError: Error {
    case unavailable, unsupported, workspaceUnavailable, openFailed
}

/// 顺序由用户管理。用条目本身定位，避免过滤后的行号误删原列表中的其他项。
struct QuickLaunchList {
    private(set) var items: [QuickLaunchItem] = []

    init(records: [[String: String]], workspaces: [Int: QuickLaunchItem] = [:]) {
        var seen = Set<QuickLaunchItem>()
        var seenIDs = Set<UUID>()
        let byID = Dictionary(grouping: workspaces.values, by: \.workspaceID)
        for record in records {
            let id = record["workspaceID"].flatMap(UUID.init(uuidString:))
            guard record["workspaceID"] == nil || id != nil else { continue }
            guard let raw = record["kind"], let kind = QuickLaunchItem.Kind(rawValue: raw),
                  let path = record["path"], let item = QuickLaunchItem(kind: kind, path: path, workspaceID: id)
            else { continue }
            if let id {
                guard seenIDs.insert(id).inserted else { continue }
                if let matches = byID[id], matches.count == 1 { items.append(matches[0]) }
                else { items.append(item) }
            } else if seen.insert(item).inserted {
                items.append(item)
            }
        }
    }

    func matching(_ query: String) -> [QuickLaunchItem] {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return items }
        return items.filter { item in
            words.allSatisfy { item.path.localizedStandardContains(String($0)) }
        }
    }

    mutating func add(_ additions: [QuickLaunchItem]) {
        var seen = Set(items)
        var ids = Set(items.compactMap(\.workspaceID))
        for item in additions where seen.insert(item).inserted {
            if let id = item.workspaceID, !ids.insert(id).inserted { continue }
            items.append(item)
        }
    }

    mutating func remove(_ item: QuickLaunchItem) {
        items.removeAll { $0 == item }
    }

    mutating func move(_ item: QuickLaunchItem, by offset: Int) {
        guard let index = items.firstIndex(of: item), items.indices.contains(index + offset) else { return }
        items.swapAt(index, index + offset)
    }
}

/// 只切换仍在当前窗格的标签。旧会话缺少标识时要求路径唯一，绝不持久化标签下标。
@MainActor
struct QuickLaunchActions {
    let workspaces: () -> [(id: UUID?, path: String)]
    let switchWorkspace: (Int) -> Bool
    let navigate: (URL) -> Bool
    let open: (URL) -> Bool
    var otherWorkspaceIDs: () -> Set<UUID> = { [] }

    static func workspaceIDs(in window: SessionWorkspaces, excludingPane: Int? = nil) -> Set<UUID> {
        var ids = Set<UUID>()
        for pane in 0..<PaneLayout.quad.paneCount where pane != excludingPane {
            ids.formUnion(window.tabs(forPane: pane).tabs.compactMap(\.tab.workspaceID))
        }
        return ids
    }

    func availableWorkspaces() -> [Int: QuickLaunchItem] {
        let tabs = workspaces()
        guard !tabs.isEmpty else { return [:] }
        var seen = otherWorkspaceIDs()
        var ambiguous = Set<UUID>()
        for tab in tabs {
            if let id = tab.id, !seen.insert(id).inserted { ambiguous.insert(id) }
        }
        let items = tabs.map { QuickLaunchItem(kind: .workspace, path: $0.path, workspaceID: $0.id) }
        let counts = Dictionary(grouping: items.compactMap { $0 }, by: \.path)
        var available: [Int: QuickLaunchItem] = [:]
        for (index, item) in items.enumerated() {
            guard let item else { continue }
            if let id = item.workspaceID {
                guard !ambiguous.contains(id) else { continue }
            } else if counts[item.path]?.count != 1 { continue }
            available[index] = item
        }
        return available
    }

    func launch(_ item: QuickLaunchItem, willSwitch: (([Int: QuickLaunchItem]) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        // 已关闭的工作区可能指向离线卷。先确认标签仍存在，避免去探测过期路径。
        if item.kind == .workspace, !availableWorkspaces().values.contains(item) {
            throw QuickLaunchError.workspaceUnavailable
        }
        let url = item.url
        let current = try await QuickLaunchItem.inspect(url)
        try Task.checkCancellation()
        let opened: Bool
        switch item.kind {
        case .workspace:
            guard current.kind == .folder else { throw QuickLaunchError.unavailable }
            // 检查文件期间标签可能被关闭、移动或切换目录，必须在主线程重新匹配。
            let live = availableWorkspaces()
            guard let index = live.first(where: { $0.value == item })?.key else {
                throw QuickLaunchError.workspaceUnavailable
            }
            willSwitch?(live)
            try Task.checkCancellation()
            opened = switchWorkspace(index)
        case .folder:
            guard current == item else { throw QuickLaunchError.unavailable }
            opened = navigate(url)
        case .application, .file:
            guard current == item else { throw QuickLaunchError.unavailable }
            opened = open(url)
        }
        guard opened else { throw QuickLaunchError.openFailed }
    }
}
