import ArchiveEngine
import Foundation

/// 行号只在同一次只读快照内有效。刷新归档时整体替换导航和选区。
struct ArchiveBrowserNavigation {
    enum Step { case enter(Int), up, back, forward }
    private struct Location {
        let folders: [ArchiveEntry]
        let selection: IndexSet
    }

    let listing: ArchiveListing
    private var folders: [ArchiveEntry] = []
    private var back: [Location] = []
    private var forward: [Location] = []

    init(_ listing: ArchiveListing) {
        self.listing = listing
    }

    var path: String { folders.last?.path ?? "" }
    var rows: [ArchiveEntry] { listing.children(of: path) }
    var canGoUp: Bool { !folders.isEmpty }
    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }

    /// 只交给引擎本级选中的原始路径，目录递归及目标命名均由引擎负责。
    func selectedPaths(_ selection: IndexSet) -> [String] {
        let entries = rows
        guard let last = selection.last, entries.indices.contains(last) else { return [] }
        return selection.map { entries[$0].path }
    }

    /// 仅在打开目标面板时检查所选子树。隐式目录本身没有加密标记。
    func requiresPassword(for selection: IndexSet) -> Bool {
        func encrypted(_ entry: ArchiveEntry) -> Bool {
            entry.isEncrypted || (entry.isDirectory && listing.children(of: entry.path).contains(where: encrypted))
        }
        let entries = rows
        return selection.contains { entries.indices.contains($0) && encrypted(entries[$0]) }
    }

    /// 返回目标目录要恢复的选区。nil 表示不能移动，保留原位置和历史。
    mutating func move(_ step: Step, selection: IndexSet) -> IndexSet? {
        let current = Location(folders: folders, selection: selection)
        switch step {
        case .enter(let index):
            let entries = rows
            guard entries.indices.contains(index), entries[index].isDirectory else { return nil }
            back.append(current)
            forward.removeAll()
            folders.append(entries[index])
            return []
        case .up:
            guard let child = folders.last,
                  let index = listing.children(of: child.parentPath).firstIndex(where: { $0.path == child.path })
            else { return nil }
            back.append(current)
            forward.removeAll()
            folders.removeLast()
            return IndexSet(integer: index)
        case .back:
            guard let previous = back.popLast() else { return nil }
            forward.append(current)
            folders = previous.folders
            return previous.selection
        case .forward:
            guard let next = forward.popLast() else { return nil }
            back.append(current)
            folders = next.folders
            return next.selection
        }
    }
}
