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
        let longTitle = "ai-manager-agent-client-2026-12-29-11-42-32"
        bar.update(titles: ["Downloads", "deliverables", "1.4.14", "1.4.14", "/", longTitle], active: 2)
        window.contentView?.layoutSubtreeIfNeeded()
        let scroll = try #require(bar.subviews.compactMap { $0 as? NSScrollView }.first)
        #expect(!scroll.automaticallyAdjustsContentInsets)
        #expect(scroll.contentView.bounds.height == bar.bounds.height)
        for i in [2, 3, 4, 5] {
            let frame = try #require(bar.uiTestItemFrame(i))
            let label = NSPoint(x: frame.midX, y: frame.midY)
            #expect(bar.uiTestHitsItem(i, at: label))
            #expect(bar.uiTestHitsItem(i, at: NSPoint(x: frame.midX, y: 1)))
            let item = try #require(bar.hitTest(bar.convert(label, to: row)))
            let close = try #require(item.subviews.compactMap { $0 as? NSButton }.first)
            let title = try #require(item.subviews.compactMap { $0 as? NSTextField }.first)
            let originalTitleFrame = title.frame
            #expect(close.isHidden == (i != 2))
            item.mouseEntered(with: NSEvent())
            item.layoutSubtreeIfNeeded()
            #expect(!close.isHidden)
            #expect(title.frame == originalTitleFrame)
            #expect(abs(title.frame.midX - item.bounds.midX) <= 0.5)
            #expect(close.frame.width >= 24 && close.frame.height >= 24)
            #expect(item.bounds.contains(close.frame))
            #expect(close.frame.maxX <= title.frame.minX)
            #expect(bar.uiTestHitsItem(i, at: label))
            let cell = try #require(close.cell)
            let rect = close.convert(close.bounds, to: row)
            for x in [rect.minX + 1, rect.midX, rect.maxX - 1] {
                for y in [rect.minY + 1, rect.midY, rect.maxY - 1] {
                    let point = NSPoint(x: x, y: y)
                    #expect(bar.hitTest(point) === close)
                    // 路由到 NSButton 后，原生 cell 也必须接受图标外的点击。
                    let event = try #require(NSEvent.mouseEvent(
                        with: .leftMouseDown, location: row.convert(point, to: nil), modifierFlags: [],
                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                        eventNumber: 0, clickCount: 1, pressure: 1))
                    #expect(cell.hitTest(for: event, in: close.bounds, of: close).contains(.trackableArea))
                }
            }
            let edge = NSPoint(x: rect.maxX - 1, y: rect.maxY - 1)
            let hit = try #require(bar.hitTest(edge) as? NSButton)
            hit.performClick(nil)
            item.mouseExited(with: NSEvent())
            #expect(close.isHidden == (i != 2))
            #expect(bar.hitTest(edge) === (i == 2 ? close : item))
        }
        #expect(closed == [2, 3, 4, 5])
        #expect(selected.isEmpty)

        // 切换、改名和关闭其他标签都会重建视图。鼠标不动时，当前页也要能直接关闭。
        for (titles, active) in [(["Downloads", "资料", "归档"], 1),
                                 (["Downloads", "新目录", "归档"], 1),
                                 (["Downloads", "归档"], 0)] {
            bar.update(titles: titles, active: active)
            window.contentView?.layoutSubtreeIfNeeded()
            let f = try #require(bar.uiTestItemFrame(active))
            let p = NSPoint(x: f.minX + 12, y: f.midY)
            let button = try #require(bar.hitTest(bar.convert(p, to: row)) as? NSButton)
            #expect(!button.isHidden)
            #expect(bar.uiTestHitsItem(active, at: NSPoint(x: f.midX, y: f.midY)))
        }

        bar.update(titles: ["Downloads"], active: 0)
        window.contentView?.layoutSubtreeIfNeeded()
        let frame = try #require(bar.uiTestItemFrame(0))
        let left = NSPoint(x: frame.minX + 8, y: frame.midY)
        let single = try #require(bar.hitTest(bar.convert(left, to: row)))
        single.mouseEntered(with: NSEvent())
        #expect(single.subviews.compactMap { $0 as? NSButton }.allSatisfy { $0.isHidden })
        #expect(bar.uiTestHitsItem(0, at: left))
    }
}

/// 让 AppKit 按固定的窗口坐标重建标签，测试不移动真实鼠标。
@MainActor
private final class TabPointerWindow: NSWindow {
    var pointer = NSPoint.zero
    override var isKeyWindow: Bool { true }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}

@MainActor
@Test func stationaryPointerKeepsInactiveTabClosableAfterRefresh() async throws {
    _ = NSApplication.shared
    let window = TabPointerWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 40),
                                  styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = try #require(window.contentView)
    let bar = TabBarView(frame: host.bounds)
    bar.itemHeight = 28
    host.addSubview(bar)
    bar.update(titles: ["Downloads", "Work"], active: 1)
    host.layoutSubtreeIfNeeded()
    let first = try #require(bar.uiTestItemFrame(0))
    let point = NSPoint(x: first.minX + 12, y: first.midY)
    window.pointer = bar.convert(point, to: nil)
    bar.update(titles: ["Downloads", "Documents"], active: 1)
    host.layoutSubtreeIfNeeded()
    // 等待本轮标签布局和滚动完毕，全程不派发 mouseEntered。
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
    let hit = try #require(bar.hitTest(bar.convert(point, to: host)) as? NSButton)
    #expect(!hit.isHidden)
}

@MainActor
@Test func tabBarOnlyReservesUpdateSpaceWhenAvailable() throws {
    _ = NSApplication.shared
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 40))
    let bar = TabBarView(frame: host.bounds)
    host.addSubview(bar)
    let scroll = try #require(bar.subviews.compactMap { $0 as? NSScrollView }.first)
    let plus = try #require(bar.subviews.compactMap { $0 as? NSButton }.first)
    host.layoutSubtreeIfNeeded()
    let availableWidth = scroll.frame.width
    let plusFrame = plus.frame
    let update = VersionBadgeView()
    var clicked = false
    update.onClick = { clicked = true }
    bar.setTrailingAccessory(update)
    host.layoutSubtreeIfNeeded()
    #expect(update.isHidden && update.frame.width == 0)
    #expect(scroll.frame.width == availableWidth)

    update.setUpdateAvailable(true)
    host.layoutSubtreeIfNeeded()
    #expect(update.title.isEmpty && update.image != nil)
    #expect(update.toolTip == L10n.t("badge.updateAvailableGeneric"))
    #expect(scroll.frame.width == availableWidth - 24)
    let p = update.convert(NSPoint(x: update.bounds.midX, y: update.bounds.midY), to: host)
    #expect(bar.hitTest(p) === update)
    update.performClick(nil)
    #expect(clicked)

    update.setUpdateAvailable(false)
    host.layoutSubtreeIfNeeded()
    #expect(update.isHidden && scroll.frame.width == availableWidth)
    #expect(plus.frame == plusFrame)
    #expect(bar.hitTest(NSPoint(x: plusFrame.midX, y: plusFrame.midY)) === plus)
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
