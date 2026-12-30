import Foundation
import SessionStore

/// 一个窗格的顶部标签。只有当前标签挂载视图，其他标签只保存目录状态与前后退历史。
@MainActor
final class WorkspaceManager {
    typealias History = (back: [URL], forward: [URL])
    private struct Entry {
        let id: UUID
        var pane: SessionPane
        var history: History

        init(pane: SessionPane, history: History = ([], []), id: UUID = UUID()) {
            self.id = id
            self.pane = pane
            // 标识只随快照持久化，不能影响窗格判断是否需要重新加载内容。
            self.pane.tab.workspaceID = nil
            self.history = history
        }

        var snapshot: SessionPane {
            var saved = pane
            saved.tab.workspaceID = id
            return saved
        }
    }

    private var entries: [Entry]
    private(set) var activeIndex: Int
    private var closedStack: [Entry] = []
    /// 最近使用的标签排在最前，关闭当前标签时优先返回上一次访问的位置。
    private var mru: [Int]

    init(initial: SessionPane) {
        entries = [Entry(pane: initial)]
        activeIndex = 0
        mru = [0]
    }

    init?(restoring tabs: SessionPaneTabs) {
        guard !tabs.tabs.isEmpty else { return nil }
        let counts = Dictionary(grouping: tabs.tabs.compactMap(\.tab.workspaceID), by: { $0 })
        entries = tabs.tabs.map { pane in
            // 重号时没有任何一项能证明自己就是原标签，第一项也不能沿用旧 ID。
            let unique = pane.tab.workspaceID.flatMap { counts[$0]?.count == 1 ? $0 : nil }
            return Entry(pane: pane, id: unique ?? UUID())
        }
        activeIndex = min(max(0, tabs.activeIndex), entries.count - 1)
        mru = [activeIndex]
    }

    var count: Int { entries.count }
    var activeState: SessionPane { entries[activeIndex].pane }
    var activeID: UUID { entries[activeIndex].id }
    var activeHistory: History { entries[activeIndex].history }
    var canReopenClosed: Bool { !closedStack.isEmpty }
    var snapshot: SessionPaneTabs {
        SessionPaneTabs(tabs: entries.map(\.snapshot), activeIndex: activeIndex)
    }

    /// 工作区标签标题 = 目录名；仅当存在不同路径共享同一末尾目录名时才带父目录区分（避免"documents | documents"歧义）
    func titles() -> [String] {
        let paths = entries.map { $0.pane.tab.path }
        let baseNames = paths.map { p -> String in
            guard !p.isEmpty else { return "—" }
            return p == "/" ? "/" : (p as NSString).lastPathComponent
        }
        var pathsByBase: [String: Set<String>] = [:]
        for (p, n) in zip(paths, baseNames) where !p.isEmpty {
            pathsByBase[n, default: []].insert((p as NSString).standardizingPath)
        }
        return zip(paths, baseNames).map { path, base in
            guard (pathsByBase[base]?.count ?? 0) > 1, !path.isEmpty, path != "/" else { return base }
            let comps = (path as NSString).pathComponents.filter { $0 != "/" }
            if comps.count >= 2 {
                return "\(comps[comps.count - 2])/\(base)"
            }
            return base
        }
    }

    func toolTips() -> [String] {
        entries.map { ($0.pane.tab.path as NSString).abbreviatingWithTildeInPath }
    }

    func syncActive(_ pane: SessionPane, history: History) {
        entries[activeIndex] = Entry(pane: pane, history: history, id: entries[activeIndex].id)
    }

    /// 记录活跃（去重前插；所有 activeIndex 变更处都要过这里）
    private func touch(_ index: Int) {
        mru.removeAll { $0 == index }
        mru.insert(index, at: 0)
    }

    func append(_ pane: SessionPane, limit: Int, history: History) {
        append(Entry(pane: pane, history: history), limit: limit)
    }

    private func append(_ entry: Entry, limit: Int) {
        entries.append(entry)
        if limit > 0, entries.count > limit {
            let dropped = entries.count - limit
            entries.removeFirst(dropped)
            mru = mru.compactMap { $0 >= dropped ? $0 - dropped : nil }
        }
        activeIndex = entries.count - 1
        touch(activeIndex)
    }

    /// 切到指定工作区（越界忽略）
    func switchTo(_ index: Int) {
        guard entries.indices.contains(index) else { return }
        activeIndex = index
        touch(index)
    }

    private func rememberClosed(at index: Int) {
        closedStack.append(entries.remove(at: index))
        if closedStack.count > 20 { closedStack.removeFirst() }
    }

    @discardableResult
    func close(at index: Int) -> Bool {
        guard entries.count > 1, entries.indices.contains(index) else { return false }
        rememberClosed(at: index)
        let wasActive = index == activeIndex
        mru.removeAll { $0 == index }
        mru = mru.map { $0 > index ? $0 - 1 : $0 }
        if wasActive {
            activeIndex = mru.first ?? min(index, entries.count - 1)
        } else if index < activeIndex {
            activeIndex -= 1
        }
        touch(activeIndex)
        return true
    }

    /// 重新打开最近关闭的工作区（⇧⌘T）
    @discardableResult
    func reopenLastClosed(limit: Int) -> Bool {
        guard let item = closedStack.popLast() else { return false }
        append(item, limit: limit)
        return true
    }

    func duplicate(at index: Int, limit: Int) {
        guard entries.indices.contains(index) else { return }
        let source = entries[index]
        append(source.pane, limit: limit, history: source.history)
    }

    func closeOthers(keeping index: Int) {
        guard entries.indices.contains(index), count > 1 else { return }
        for i in entries.indices.reversed() where i != index { rememberClosed(at: i) }
        activeIndex = 0
        mru = [0]
    }

    func closeToRight(of index: Int) {
        guard entries.indices.contains(index), index + 1 < count else { return }
        for i in ((index + 1)..<count).reversed() { rememberClosed(at: i) }
        if activeIndex > index { activeIndex = index }
        mru = mru.filter { $0 < count }
        touch(activeIndex)
    }

    /// 循环切换（⌃⇥ / ⌃⇧⇥）
    func cycle(backward: Bool) {
        guard entries.count > 1 else { return }
        activeIndex = (activeIndex + (backward ? -1 : 1) + entries.count) % entries.count
        touch(activeIndex)
    }
}

extension SessionWorkspaces {
    /// 旧版同一窗口的各列共享一个标签下标。按列投影，保留同名标签及各自的排序、视图设置。
    func tabs(forPane index: Int) -> SessionPaneTabs {
        if index > 0, let secondaryPaneTabs, secondaryPaneTabs.indices.contains(index - 1) {
            return secondaryPaneTabs[index - 1]
        }
        var tabs: [SessionPane] = []
        let activeSlot = min(max(0, activeWorkspace), max(0, workspaces.count - 1))
        var selected = 0
        for (slot, workspace) in workspaces.enumerated() where workspace.panes.indices.contains(index) {
            if slot == activeSlot { selected = tabs.count }
            tabs.append(workspace.panes[index])
        }
        return SessionPaneTabs(tabs: tabs, activeIndex: selected)
    }
}

extension SessionSnapshot {
    /// 现代会话的 SessionWindow 还携带其他窗格的内容副本；只按恢复实际使用的
    /// 标签组计数。旧版没有 secondaryPaneTabs 时沿用按列拆分的语义。
    var workspaceIDCounts: [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for window in windows {
            for index in 0..<PaneLayout.quad.paneCount {
                for pane in window.tabs(forPane: index).tabs {
                    if let id = pane.tab.workspaceID { counts[id, default: 0] += 1 }
                }
            }
        }
        return counts
    }

    /// 建窗前一次性检查整个会话。全部重号实例都取新 ID，旧引用不按路径或顺序猜测归属。
    mutating func repairWorkspaceIDs() -> Set<UUID> {
        let duplicates = Set(workspaceIDCounts.compactMap { $0.value > 1 ? $0.key : nil })
        guard !duplicates.isEmpty else { return [] }
        func repair(_ pane: inout SessionPane) {
            if let id = pane.tab.workspaceID, duplicates.contains(id) { pane.tab.workspaceID = UUID() }
        }
        for w in windows.indices {
            for slot in windows[w].workspaces.indices {
                for pane in windows[w].workspaces[slot].panes.indices {
                    repair(&windows[w].workspaces[slot].panes[pane])
                }
            }
            if var secondary = windows[w].secondaryPaneTabs {
                for group in secondary.indices {
                    for tab in secondary[group].tabs.indices { repair(&secondary[group].tabs[tab]) }
                }
                windows[w].secondaryPaneTabs = secondary
            }
        }
        return duplicates
    }
}
