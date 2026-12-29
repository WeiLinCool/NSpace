import AppKit
import SessionStore
import Testing
@testable import NSpaceApp

@MainActor
@Test func closeButtonTargetsOnlyItsTab() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 670),
                          styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let row = NSView(frame: NSRect(x: 0, y: 630, width: 1100, height: 40))
    window.contentView?.addSubview(row)
    for offset: CGFloat in [0, 80] {
        let bar = TabBarView(frame: NSRect(x: offset, y: 0, width: 1100 - offset, height: 40))
        row.addSubview(bar)
        defer { bar.removeFromSuperview() }
        bar.itemHeight = 28
        var closed: [Int] = []
        var selected: [Int] = []
        bar.onClose = { closed.append($0) }
        bar.onSelect = { selected.append($0) }
        bar.update(titles: ["Downloads", "deliverables", "1.4.14", "1.4.14", "dist"], active: 2)
        window.contentView?.layoutSubtreeIfNeeded()
        for i in [2, 3] {
            let frame = try #require(bar.uiTestItemFrame(i))
            let label = NSPoint(x: frame.midX, y: frame.midY)
            #expect(bar.uiTestHitsItem(i, at: label))
            #expect(bar.uiTestHitsItem(i, at: NSPoint(x: frame.midX, y: 1)))
            let item = try #require(bar.hitTest(bar.convert(label, to: row)))
            let close = try #require(item.subviews.compactMap { $0 as? NSButton }.first)
            close.isHidden = false
            item.layoutSubtreeIfNeeded()
            let rect = close.convert(close.bounds, to: row)
            let point = NSPoint(x: rect.midX, y: rect.midY)
            let hit = try #require(bar.hitTest(point) as? NSButton)
            #expect(hit === close)
            hit.performClick(nil)
            close.isHidden = true
            #expect(bar.hitTest(point) === item)
        }
        #expect(closed == [2, 3])
        #expect(selected.isEmpty)
    }
}

@MainActor
@Test func switchingAndClosingTabsKeepsOtherPaneIntact() throws {
    _ = NSApplication.shared
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let fs = FileManager.default
    try fs.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fs.removeItem(at: root) }
    func pane(_ name: String) throws -> SessionPane {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try fs.createDirectory(at: dir, withIntermediateDirectories: false)
        return SessionPane(tab: SessionTab(path: dir.path, viewMode: PaneViewMode.list.rawValue))
    }
    let dist = try pane("dist"), home = try pane("home")
    let deliveries = try pane("deliverables"), documents = try pane("Documents")
    let legacy = SessionWorkspaces(workspaces: [
        SessionWindow(layoutRaw: PaneLayout.dualH.rawValue, panes: [dist, home], activePaneIndex: 0),
        SessionWindow(layoutRaw: PaneLayout.dualH.rawValue, panes: [deliveries, documents], activePaneIndex: 1),
    ], activeWorkspace: 0)
    let grid = PaneGridController(initialDirectory: root)
    // 主窗口会在位置更新时立即同步标签和触发会话保存。不能把还没恢复的另一侧写回存档。
    grid.onActiveLocationChange = { [weak grid] _ in
        grid?.syncActiveWorkspace()
        _ = grid?.workspaceSnapshot()
    }
    grid.restoreWorkspaces(legacy)
    defer { grid.visiblePanes.forEach { $0.suspendPane() } }
    let left = grid.visiblePanes[0], right = grid.visiblePanes[1]
    let rightContext = right.activeTab
    right.restoreBrowserHistory(back: [root], forward: [])
    grid.syncActiveWorkspace()
    grid.activeWorkspaces.switchTo(1)
    grid.restoreActiveWorkspace()
    #expect(grid.activePane === left)
    #expect(left.sessionPane() == deliveries)
    #expect(right.activeTab === rightContext)
    #expect(right.sessionPane() == home)
    #expect(right.browserHistorySnapshot().back == [root])

    grid.setActivePane(1)
    let leftContext = left.activeTab
    #expect(grid.activeWorkspaces.titles() == ["home", "Documents"])
    grid.syncActiveWorkspace()
    grid.activeWorkspaces.cycle(backward: false)
    grid.restoreActiveWorkspace()
    #expect(right.sessionPane() == documents)
    #expect(left.activeTab === leftContext)
    #expect(grid.activeWorkspaces.close(at: 1))
    grid.restoreActiveWorkspace()
    #expect(right.sessionPane() == home)
    #expect(right.browserHistorySnapshot().back == [root])
    #expect(left.activeTab === leftContext)
    #expect(grid.activeWorkspaces.reopenLastClosed(limit: 0))
    grid.restoreActiveWorkspace()
    #expect(right.sessionPane() == documents)
    #expect(left.activeTab === leftContext)

    grid.setActivePane(0)
    #expect(grid.activeWorkspaces.close(at: 0))
    #expect(grid.activeWorkspaces.activeIndex == 0)
    #expect(left.activeTab === leftContext)
    let data = try JSONEncoder().encode(grid.workspaceSnapshot())
    let restored = PaneGridController(initialDirectory: root)
    restored.restoreWorkspaces(try JSONDecoder().decode(SessionWorkspaces.self, from: data))
    defer { restored.visiblePanes.forEach { $0.suspendPane() } }
    #expect(restored.layout == .dualH)
    #expect(restored.activeWorkspaces.count == 1)
    #expect(restored.visiblePanes[0].sessionPane() == deliveries)
    #expect(restored.visiblePanes[1].sessionPane() == documents)
    restored.setActivePane(1)
    #expect(restored.activeWorkspaces.count == 2)
    #expect(restored.activeWorkspaces.activeIndex == 1)

    // 收起右侧后重新打开窗口，右侧的独立标签也应保留。
    restored.apply(layout: .single)
    let reopened = PaneGridController(initialDirectory: root)
    reopened.restoreWorkspaces(restored.workspaceSnapshot())
    #expect(reopened.layout == .single)
    reopened.apply(layout: .dualH)
    defer { reopened.visiblePanes.forEach { $0.suspendPane() } }
    reopened.setActivePane(1)
    #expect(reopened.activeWorkspaces.titles() == ["home", "Documents"])
    #expect(reopened.activePane.sessionPane() == documents)
    #expect(reopened.visiblePanes[0].sessionPane() == deliveries)
}

@MainActor
@Test func tabHistorySurvivesClosingDuplicatingAndLimiting() {
    let first = SessionPane(tab: SessionTab(path: "/one"))
    let second = SessionPane(tab: SessionTab(path: "/two"))
    let third = SessionPane(tab: SessionTab(path: "/three"))
    let history: WorkspaceManager.History = ([URL(fileURLWithPath: "/previous")], [])
    let tabs = WorkspaceManager(initial: first)
    tabs.append(second, limit: 0, history: history)
    tabs.append(third, limit: 0, history: ([], []))
    tabs.switchTo(1)
    tabs.switchTo(0)
    #expect(tabs.close(at: 0))
    #expect(tabs.activeState == second)
    #expect(tabs.activeHistory.back == history.back)
    tabs.duplicate(at: 0, limit: 2)
    #expect(tabs.titles() == ["three", "two"])
    #expect(tabs.activeHistory.back == history.back)
    tabs.closeToRight(of: 0)
    #expect(tabs.activeState == third)
    #expect(tabs.reopenLastClosed(limit: 2))
    #expect(tabs.activeHistory.back == history.back)
    tabs.closeOthers(keeping: 1)
    #expect(tabs.activeState == second)
    #expect(!tabs.close(at: 0))
    #expect(!tabs.close(at: 42))
}
