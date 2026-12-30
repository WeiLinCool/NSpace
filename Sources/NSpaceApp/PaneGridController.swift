import AppKit
import SessionStore

/// 窗格布局（QSpace 12 布局的 v1 子集）
enum PaneLayout: Int, CaseIterable {
    case single = 1     // 单窗格
    case dualH          // 双列（左右）
    case dualV          // 双行（上下）
    case tripleH        // 三列
    case quad           // 四宫格

    var paneCount: Int {
        switch self {
        case .single: 1
        case .dualH, .dualV: 2
        case .tripleH: 3
        case .quad: 4
        }
    }

    /// 本地化名键（菜单/设置窗/注册表共用，避免键散落）
    var titleKey: String {
        switch self {
        case .single: "layout.single"
        case .dualH: "layout.dualH"
        case .dualV: "layout.dualV"
        case .tripleH: "layout.tripleH"
        case .quad: "layout.quad"
        }
    }

    var localizedName: String { L10n.t(titleKey) }

    var symbolName: String {
        switch self {
        case .single: "rectangle"
        case .dualH: "rectangle.split.2x1"
        case .dualV: "rectangle.split.1x2"
        case .tripleH: "rectangle.split.3x1"
        case .quad: "rectangle.split.2x2"
        }
    }
}

/// 窗格网格 + 焦点协调：窗格池懒建、切布局保状态、Tab 循环焦点、活动窗格高亮。
/// 切走的窗格 hidden-not-destroyed（浏览上下文/历史/滚动位置全保留）
@MainActor
final class PaneGridController: NSViewController {
    private(set) var layout: PaneLayout = .single
    /// 窗格池：最多 4 个，懒创建，切布局不销毁
    private var pool: [PaneViewController] = []
    // 每个窗格的标签独立。恢复会话时可先保留尚未显示的标签，不为它们启动目录监听。
    private var tabGroups: [WorkspaceManager] = []
    // 安装浏览上下文会同步触发位置/焦点回调。在全部就绪前不要把半成品写回标签。
    private var restoringTabs = false
    var activeWorkspaces: WorkspaceManager { tabGroups[activePaneIndex] }
    private(set) var activePaneIndex = 0
    private let initialDirectory: URL

    /// 文件操作桥（由 MainWindowController 注入后下传各窗格）
    var coordinator: FileOpsCoordinator? {
        didSet { pool.forEach { $0.coordinator = coordinator } }
    }

    var onActiveLocationChange: ((URL) -> Void)?
    /// 活动窗格计数/选中变化上抛（甲板动作按钮 enabled 重验；M17）
    var onActiveStatusChange: (() -> Void)?

    var activePane: PaneViewController { pool[activePaneIndex] }
    var visiblePanes: [PaneViewController] { Array(pool.prefix(layout.paneCount)) }
    var visiblePaneCount: Int { layout.paneCount }
    func isPaneActive(_ pane: PaneViewController) -> Bool { activePane === pane }

    init(initialDirectory: URL) {
        self.initialDirectory = initialDirectory
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    override func loadView() {
        view = NSView()
        ensurePanes(count: layout.paneCount)
        rebuildGrid()
    }

    // MARK: 布局切换（⌃⌘1..5 / 工具栏）

    func apply(layout newLayout: PaneLayout) {
        guard newLayout != layout else { return }
        layout = newLayout
        ensurePanes(count: layout.paneCount)
        // 北极星：布局切走的窗格整体挂起（watcher 真停），切回的恢复（mtime 变才重载）
        for (i, pane) in pool.enumerated() {
            if i < layout.paneCount { pane.resumePane() } else { pane.suspendPane() }
        }
        if activePaneIndex >= layout.paneCount { setActivePane(0) }
        rebuildGrid()
        // rebuildGrid 会 removeFromSuperview 掉旧层级：挂在被移除视图上的 firstResponder 会被
        // AppKit 打回窗口本身（不是任何 NSView）——从此键盘全哑，用户得先随便点一下才恢复。
        // 地址栏正在编辑时（firstResponder 是 field editor）最容易撞上。重建后显式把焦点收口。
        view.window?.makeFirstResponder(activePane.focusTarget)
    }

    private func ensurePanes(count: Int) {
        while pool.count < count {
            let index = pool.count
            // 新窗格开在活动窗格的当前位置（QSpace 惯例），首个开初始目录
            let dir = pool.isEmpty ? initialDirectory : activePane.activeTab.browser.current
            let pane = PaneViewController(directory: dir)
            pane.coordinator = coordinator
            pane.isPaneActiveProvider = { [weak self, weak pane] in
                guard let self, let pane else { return false }
                return self.isPaneActive(pane)
            }
            pane.onRequestFocus = { [weak self, weak pane] in
                guard let self, !self.restoringTabs, let pane,
                      let i = self.pool.firstIndex(where: { $0 === pane }) else { return }
                self.setActivePane(i, focusContent: false)
            }
            pane.onLocationChange = { [weak self, weak pane] url in
                guard let self, let pane else { return }
                if !self.restoringTabs, pane === self.activePane { self.onActiveLocationChange?(url) }
            }
            pane.onStatusChange = { [weak self, weak pane] in
                guard let self, let pane else { return }
                if !self.restoringTabs, pane === self.activePane { self.onActiveStatusChange?() }
            }
            if tabGroups.indices.contains(index) {
                pane.restoreSession(tabGroups[index].activeState, workspaceID: tabGroups[index].activeID)
            } else {
                tabGroups.append(WorkspaceManager(initial: pane.sessionPane()))
            }
            addChild(pane)
            pool.append(pane)
        }
    }

    private var currentGrid: NSView?
    private var needsEqualize = false

    private func rebuildGrid() {
        view.subviews.forEach { $0.removeFromSuperview() }
        let panes = visiblePanes.map(\.view)
        let grid: NSView
        switch layout {
        case .single:
            grid = panes[0]
        case .dualH:
            grid = makeSplit(vertical: true, panes)
        case .dualV:
            grid = makeSplit(vertical: false, panes)
        case .tripleH:
            grid = makeSplit(vertical: true, panes)
        case .quad:
            let top = makeSplit(vertical: true, [panes[0], panes[1]])
            let bottom = makeSplit(vertical: true, [panes[2], panes[3]])
            grid = makeSplit(vertical: false, [top, bottom])
        }
        grid.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: view.topAnchor),
            grid.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        currentGrid = grid
        needsEqualize = true
        refreshActiveHighlight()
        view.needsLayout = true
    }

    /// 等分必须在真实布局尺寸就绪后执行；窗口尺寸未稳定前持续重equalize
    /// （只跑一次会在尺寸后续增长时把空间全给末窗格 → 首行/首列塌陷）
    private var lastLayoutSize: NSSize = .zero

    override func viewDidLayout() {
        super.viewDidLayout()
        guard needsEqualize, let grid = currentGrid,
              grid.bounds.height > 1, grid.bounds.width > 1 else { return }
        equalizeSplits(in: grid)
        if grid.bounds.size == lastLayoutSize {
            needsEqualize = false  // 连续两次布局尺寸一致 = 稳定，交还用户拖拽自由
        }
        lastLayoutSize = grid.bounds.size
    }

    private func makeSplit(vertical: Bool, _ subviews: [NSView]) -> NSSplitView {
        let split = NSSplitView()
        split.isVertical = vertical
        split.dividerStyle = .thin
        // NSSplitView 按子视图当前 frame 比例分配空间；复用窗格带着旧 frame 进来
        // 会导致某行/列塌陷 —— 显式预设等分 frame，比例分配恒 1/n（确定性，无布局时序竞态）
        let n = CGFloat(subviews.count)
        let nominal = NSSize(width: 1200, height: 800)
        for (i, sub) in subviews.enumerated() {
            sub.translatesAutoresizingMaskIntoConstraints = true
            // 必设 [.width,.height]：默认 none 会把残留 frame 转成必需固定尺寸约束，
            // 经约束引擎反推窗口坍缩（视图/布局切换后窗口被改尺寸的真凶，探针点名）
            sub.autoresizingMask = [.width, .height]
            sub.frame = vertical
                ? NSRect(x: CGFloat(i) * nominal.width / n, y: 0,
                         width: nominal.width / n, height: nominal.height)
                : NSRect(x: 0, y: CGFloat(i) * nominal.height / n,
                         width: nominal.width, height: nominal.height / n)
            split.addArrangedSubview(sub)
        }
        split.frame = NSRect(origin: .zero, size: nominal)
        return split
    }

    private func equalizeSplits(in root: NSView) {
        guard let split = root as? NSSplitView else { return }
        let count = split.arrangedSubviews.count
        let total = split.isVertical ? split.bounds.width : split.bounds.height
        guard count > 1, total > 0 else { return }
        let each = (total - CGFloat(count - 1) * split.dividerThickness) / CGFloat(count)
        for i in 1..<count {
            split.setPosition(CGFloat(i) * (each + split.dividerThickness) - split.dividerThickness, ofDividerAt: i - 1)
        }
        for sub in split.arrangedSubviews { equalizeSplits(in: sub) }
    }

    // MARK: 焦点协调

    private weak var fileMenuOwner: (any FilePaneContent)?

    /// 只跟踪当前文件菜单。构建菜单不移焦；Esc 也会结束跟踪，但不会派发 action。
    fileprivate func trackFileMenu(_ menu: NSMenu, from owner: any FilePaneContent) {
        fileMenuOwner = owner
        let center = NotificationCenter.default
        for name in [NSMenu.willSendActionNotification, NSMenu.didEndTrackingNotification] {
            center.removeObserver(self, name: name, object: nil)
            center.addObserver(self, selector: #selector(focusFileMenuOwner(_:)), name: name, object: menu)
        }
    }

    @objc private func focusFileMenuOwner(_ note: Notification) {
        // 两个回调只处理先到的一次，避免命令已打开编辑框或面板后再抢焦点。
        guard let owner = fileMenuOwner else { return }
        fileMenuOwner = nil
        guard let window = viewIfLoaded?.window, window.attachedSheet == nil, !restoringTabs,
              owner.viewIfLoaded?.window === window, owner.parent === activePane,
              !owner.isEditingName else { return }
        // 图标只读名称也借用 field editor；地址栏、重命名和其他文字编辑仍归原控件。
        if let text = window.firstResponder as? NSText, !FileIconItem.isReadOnlyNameEditor(text) { return }
        let target = activePane.focusTarget
        guard target.window === window, window.firstResponder !== target else { return }
        window.makeFirstResponder(target)
    }

    func setActivePane(_ index: Int, focusContent: Bool = true) {
        guard index < layout.paneCount else { return }
        let sameAsActive = (index == activePaneIndex)
        // 右击可只换活动窗格而暂不换第一响应者。此时旧侧待执行的单击也必须失效。
        if !sameAsActive {
            (viewIfLoaded?.window?.firstResponder as? any SingleClickRenameView)?.pendingRename.cancel()
        }
        activePaneIndex = index
        refreshActiveHighlight()                         // 幂等且廉价：多窗格 restore/首布局着色须恒执行
        if focusContent,
           let win = view.window,
           !Self.isResponderInside(win.firstResponder, view: activePane.view) {
            win.makeFirstResponder(activePane.focusTarget)
        }
        // 同窗格点击：不重推位置/状态。窗格内选中变化本就经 pane.onStatusChange 更新甲板，
        // 此处再推一次是"改选中前的旧值" → 双刷卡顿（I-33）；跨窗格切换才需要这一推。
        guard !sameAsActive, !restoringTabs else { return }
        onActiveLocationChange?(activePane.activeTab.browser.current)
        onActiveStatusChange?()
    }

    private static func isResponderInside(_ responder: NSResponder?, view: NSView) -> Bool {
        var cur = responder as? NSView
        while let v = cur {
            if v === view { return true }
            cur = v.superview
        }
        return false
    }

    /// 互换双窗格当前目录（MIT：复用各 Pane 自身导航历史）
    func swapPanes() {
        guard layout.paneCount >= 2 else { return }
        let panes = visiblePanes
        let otherIndex = (activePaneIndex + 1) % panes.count
        let a = panes[activePaneIndex]
        let b = panes[otherIndex]
        let urlA = a.activeTab.browser.current
        let urlB = b.activeTab.browser.current
        guard urlA != urlB else { return }
        a.navigate(to: urlB)
        b.navigate(to: urlA)
    }

    /// 另一窗格同步到当前活动窗格所在目录
    func syncOtherPane() {
        guard layout.paneCount >= 2 else { return }
        let panes = visiblePanes
        let otherIndex = (activePaneIndex + 1) % panes.count
        let target = activePane.activeTab.browser.current
        panes[otherIndex].navigate(to: target)
    }

    private func refreshActiveHighlight() {
        // 单窗格不描色（无歧义时不加视觉噪声）；非活动窗格仅多窗格时暗化
        let multi = layout.paneCount > 1
        for (i, pane) in pool.enumerated() {
            let active = multi && i == activePaneIndex
            pane.setActive(active, dimmed: multi && !active)
        }
    }

    /// 外观变更后重刷各窗格描色/暗化（强调色/高亮开关/暗化 alpha 即时生效）
    func refreshTheme() {
        refreshActiveHighlight()
    }

    /// Tab 键循环窗格焦点
    func cycleFocus(backward: Bool = false) {
        let count = layout.paneCount
        guard count > 1 else { return }
        let next = backward
            ? (activePaneIndex - 1 + count) % count
            : (activePaneIndex + 1) % count
        setActivePane(next)
    }


    // MARK: 会话快照/恢复（M11）

    func sessionWindow() -> SessionWindow {
        SessionWindow(layoutRaw: layout.rawValue,
                      panes: visiblePanes.map { $0.sessionPane() },
                      activePaneIndex: activePaneIndex)
    }

    func syncActiveWorkspace() {
        activeWorkspaces.syncActive(activePane.sessionPane(), history: activePane.browserHistorySnapshot())
    }

    /// 切标签只恢复当前窗格；切换布局、重建其他窗格仅在整窗会话恢复时发生。
    func restoreActiveWorkspace() {
        let pane = activePane
        let state = activeWorkspaces.activeState
        let history = activeWorkspaces.activeHistory
        restoringTabs = true
        // 快照不含筛选与选区。即使目录、排序等完全相同，换标签也要拆掉旧的命令目标。
        pane.restoreSession(state, workspaceID: activeWorkspaces.activeID)
        restoringTabs = false
        // 前后退栈恢复后，refreshChrome 再统一上报当前位置。
        pane.restoreBrowserHistory(back: history.back, forward: history.forward)
    }

    func workspaceSnapshot() -> SessionWorkspaces {
        for (index, pane) in pool.enumerated() {
            tabGroups[index].syncActive(pane.sessionPane(), history: pane.browserHistorySnapshot())
        }
        let primary = tabGroups[0].snapshot
        let current = sessionWindow()
        let windows = primary.tabs.map { tab in
            var window = current
            window.panes[0] = tab
            return window
        }
        let secondary = tabGroups.dropFirst().map { $0.snapshot }
        return SessionWorkspaces(workspaces: windows, activeWorkspace: primary.activeIndex,
                                 secondaryPaneTabs: secondary)
    }

    func restoreWorkspaces(_ saved: SessionWorkspaces) {
        guard !saved.workspaces.isEmpty else { return }
        restoringTabs = true
        _ = view
        let index = min(max(0, saved.activeWorkspace), saved.workspaces.count - 1)
        let window = saved.workspaces[index]
        if let layout = PaneLayout(rawValue: window.layoutRaw) { apply(layout: layout) }
        let savedCount = saved.secondaryPaneTabs.map { $0.count + 1 }
            ?? saved.workspaces.map { $0.panes.count }.max() ?? 1
        let count = min(PaneLayout.quad.paneCount, max(pool.count, savedCount))
        tabGroups = (0..<count).map { i in
            WorkspaceManager(restoring: saved.tabs(forPane: i))
                ?? WorkspaceManager(initial: pool.indices.contains(i) ? pool[i].sessionPane() : activePane.sessionPane())
        }
        for (i, pane) in pool.enumerated() {
            let state = tabGroups[i].activeState
            pane.restoreSession(state, workspaceID: tabGroups[i].activeID)
        }
        setActivePane(min(max(0, window.activePaneIndex), layout.paneCount - 1))
        restoringTabs = false
        onActiveLocationChange?(activePane.activeTab.browser.current)
        onActiveStatusChange?()
    }

    // MARK: 菜单命令

    @objc func applyLayout(_ sender: NSMenuItem) {
        guard let layout = PaneLayout(rawValue: sender.tag) else { return }
        apply(layout: layout)
    }
}

extension FilePaneContent {
    /// 复用三视图已经按右击选区生成的菜单，不重算目标或选区。
    func trackFileMenuFocus(_ menu: NSMenu) -> NSMenu {
        (parent?.parent as? PaneGridController)?.trackFileMenu(menu, from: self)
        return menu
    }
}

extension PaneGridController: @preconcurrency NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(applyLayout(_:)) {
            menuItem.state = menuItem.tag == layout.rawValue ? .on : .off
        }
        return true
    }
}
