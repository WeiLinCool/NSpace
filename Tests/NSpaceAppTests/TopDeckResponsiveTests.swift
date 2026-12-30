import AppKit
import Testing
@testable import NSpaceApp

/// 只给本窗的原生 cell 提供合成抬起事件。向 NSApp.postEvent 投递即使立即取回，
/// 也会让离屏 Swift Testing 运行器在下一次主线程调度前提前退出。
@MainActor
private final class DeckTestWindow: NSWindow {
    var pendingMouseUp: NSEvent?

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                            inMode mode: RunLoop.Mode, dequeue flag: Bool) -> NSEvent? {
        guard mask.contains(.leftMouseUp), let event = pendingMouseUp else {
            return super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: flag)
        }
        if flag { pendingMouseUp = nil }
        return event
    }
}

@MainActor
private final class DeckRecorder: NSObject, TopDeckDelegate, NSSplitViewDelegate {
    var sidebarWidth: CGFloat = 200
    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        (splitView as? SidebarSplitView)?.layoutColumns(savedSidebarWidth: sidebarWidth)
    }

    var modes: [PaneViewMode] = []
    var layouts: [PaneLayout] = []
    weak var deck: TopDeckView?
    var mode: PaneViewMode = .list
    func syncViewModeControl() { deck?.syncViewMode(mode.rawValue) }
    func deckSetViewMode(_ mode: PaneViewMode) {
        self.mode = mode
        modes.append(mode)
    }
    func deckSetLayout(_ layout: PaneLayout) { layouts.append(layout) }
    func deckOpenTrash() {}
    func deckEmptyTrash() {}
    func deckDropOnTrash(_ urls: [URL], from sourceWindow: NSWindow?) {}
    func deckToggleSidebar() {}
    func deckGoBack() {}
    func deckGoForward() {}
    func deckGoUp() {}
    func deckNewWorkspace() {}
    func deckSelectWorkspace(_ index: Int) {}
    func deckCloseWorkspace(_ index: Int) {}
    func deckDuplicateWorkspace(_ index: Int) {}
    func deckCloseOtherWorkspaces(keeping index: Int) {}
    func deckCloseWorkspacesToRight(of index: Int) {}
    func deckHistory(forward: Bool) -> [URL] { [] }
    func deckJumpHistory(forward: Bool, index: Int) {}
    func deckVersionBadgeClicked() {}
}

@MainActor
@Test func topDeckResponsiveControls() throws {
    _ = NSApplication.shared
    let window = DeckTestWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.minSize = NSSize(width: 600, height: 400)
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    defer { window.close() }

    // 复用主窗分栏和甲板，左列与下方窗格留空，不构造读写偏好和目录的主窗控制器。
    let split = SidebarSplitView()
    split.isVertical = true
    split.dividerStyle = .thin
    let content = NSView()
    split.addArrangedSubview(NSView())
    split.addArrangedSubview(content)
    let deck = TopDeckView()
    let recorder = DeckRecorder()
    recorder.deck = deck
    deck.deckDelegate = recorder
    split.delegate = recorder
    content.addSubview(deck)
    NSLayoutConstraint.activate([
        deck.topAnchor.constraint(equalTo: content.topAnchor),
        deck.leadingAnchor.constraint(equalTo: content.leadingAnchor),
        deck.trailingAnchor.constraint(equalTo: content.trailingAnchor),
    ])
    window.contentView = split
    deck.syncViewMode(PaneViewMode.list.rawValue)
    deck.syncLayout(.dualV)

    func controls(_ root: NSView) -> [NSSegmentedControl] {
        if let control = root as? NSSegmentedControl { return [control] }
        return root.subviews.flatMap { controls($0) }
    }
    let segments = controls(deck.toolbarRow)
    let views = try #require(segments.first { $0.trackingMode == .selectOne && $0.segmentCount == 3 })
    let layouts = try #require(segments.first { $0.segmentCount == 5 })
    let navigation = try #require(segments.first { $0.trackingMode == .momentary })

    func checkWidth(_ width: Int, _ height: Int, _ sidebar: Int) throws {
        recorder.sidebarWidth = CGFloat(sidebar)
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        if window.frame != frame { window.setFrame(frame, display: false) }
        split.isSidebarCollapsed = sidebar == 0
        deck.setSidebarCollapsed(split.isSidebarCollapsed)
        split.layoutColumns(savedSidebarWidth: CGFloat(sidebar))
        split.layoutSubtreeIfNeeded()
        try #require(content.frame.width == CGFloat(width - sidebar) - split.dividerThickness)
        try #require(deck.frame.width == content.frame.width)
        try #require(deck.frame.height == deck.tabRow.frame.height + deck.toolbarRow.frame.height + 2)
        try #require(hits(views) == 84 && hits(layouts) == 140 && hits(navigation) == 78,
                     "window \(width)×\(height), sidebar \(sidebar)")
        try #require(views.selectedSegment == recorder.mode.rawValue)
        try #require(layouts.selectedSegment == 2)
        try #require(views.frame.height == 24 && layouts.frame.height == 24)
        try #require(views.frame.midY == layouts.frame.midY)
        let nav = navigation.convert(navigation.bounds, to: deck.toolbarRow)
        if deck.frame.width >= 509 {
            try #require(deck.toolbarRow.frame.height == 36 && nav.midY == views.frame.midY)
        } else {
            try #require(deck.toolbarRow.frame.height == 64 && nav.minY >= views.frame.maxY + 4)
        }
    }
    func hits(_ control: NSSegmentedControl) -> Int {
        let rect = control.convert(control.bounds, to: split.superview)
        return (0..<Int(rect.width)).count { x in
            split.hitTest(NSPoint(x: rect.minX + CGFloat(x) + 0.5, y: rect.midY)) === control
        }
    }
    func click(_ control: NSSegmentedControl, _ index: Int) throws {
        let center = NSPoint(x: (CGFloat(index) + 0.5) * 28, y: control.bounds.midY)
        try #require(split.hitTest(control.convert(center, to: split.superview)) === control)
        let point = control.convert(center, to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let down = try mouse(.leftMouseDown)
        // 离屏窗可能没有有效 windowNumber。直接给原生 cell 一个完整的按下/抬起序列。
        let cell = try #require(control.cell)
        window.pendingMouseUp = try mouse(.leftMouseUp)
        let tracked = cell.trackMouse(with: down, in: control.bounds, of: control, untilMouseUp: true)
        try #require(window.pendingMouseUp == nil)
        #expect(tracked)
        #expect(control.selectedSegment == index)
    }
    func checkNames(_ control: NSSegmentedControl, _ label: String, _ names: [String]) throws {
        #expect(control.accessibilityLabel() == label)
        let children = try #require(control.cell?.accessibilityChildren())
        try #require(children.count == names.count)
        for (index, name) in names.enumerated() {
            let child = try #require(children[index] as? any NSAccessibilityProtocol)
            #expect(child.accessibilityLabel() == name)
            #expect(control.toolTip(forSegment: index) == name)
        }
    }
    for size in [(600, 400, 320), (1100, 700, 200), (600, 400, 160), (600, 400, 0),
                 (829, 400, 320), (830, 400, 320), (600, 400, 320), (1100, 700, 200)] {
        try checkWidth(size.0, size.1, size.2)
        try checkNames(views, L10n.t("menu.view"),
                       ["menu.viewAsIcons", "menu.viewAsList", "menu.viewAsColumns"].map { L10n.t($0) })
        try checkNames(layouts, L10n.t("menu.layout"), PaneLayout.allCases.map(\.localizedName))
        recorder.modes = []
        recorder.layouts = []
        for index in 0..<3 { try click(views, index) }
        for index in 0..<5 { try click(layouts, index) }
        #expect(recorder.modes == [.icons, .list, .columns])
        #expect(recorder.layouts == PaneLayout.allCases)
        // 模拟菜单/快捷键经当前窗格状态更新回灌，下一次跨过换行阈值仍须保留选中。
        recorder.mode = .list
        deck.validateActions(hasSelection: false)
        deck.syncLayout(.dualV)
        #expect(views.selectedSegment == 1 && layouts.selectedSegment == 2)
    }
    // 750pt 时只拖分隔条就会跨过单行所需的 509pt，校验正在键盘操作的控件没有被替换。
    for (width, height) in [(600, 400), (750, 400), (1100, 700)] {
        try #require(window.makeFirstResponder(views))
        for sidebar in 160...320 {
            try checkWidth(width, height, sidebar)
            try #require(window.firstResponder === views)
        }
    }
    try #require(window.makeFirstResponder(layouts))
    for width in 600...1100 {
        try checkWidth(width, 400, 320)
        try #require(window.firstResponder === layouts)
    }
}
