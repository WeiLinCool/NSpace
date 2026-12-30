import AppKit
import StashStore

/// 无边框按钮用整个 frame 做布局。原生 bezel 的对齐内边距会让实际命中框大于约束尺寸。
private final class StashShelfButton: NSButton {
    override var alignmentRectInsets: NSEdgeInsets { .init() }
    override var acceptsFirstResponder: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }

    func setActionName(_ name: String) {
        toolTip = name
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(name)
    }

    // 仅处理自身获焦时的无修饰空格，避免注册窗口级快捷键或长按重复提交命令。
    override func keyDown(with event: NSEvent) {
        guard window?.firstResponder === self, event.keyCode == 49,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        if acceptsFirstResponder && !event.isARepeat { performClick(nil) }
    }

    override func accessibilityPerformPress() -> Bool {
        guard acceptsFirstResponder else { return false }
        performClick(nil)
        return true
    }
}

/// 暂存架专区（QSpace 式堆叠牌堆，M14/M16/M17）：B2 hover-reveal——
/// 常态只见牌堆 + 计数药丸（居中）；悬停 150ms 在药丸上方浮出动作条（overlay 浮层，不改布局）；
/// 拖拽悬停显示 accent 发丝内圈投放高亮。隐性语义：操作零文字，官方 SF Symbol + tooltip。
@MainActor
final class StashShelfView: NSView {
    private(set) weak var controller: StashShelfController?

    private let localize: (String) -> String
    private let accentColor: () -> NSColor
    private let presentMenu: (NSMenu, NSButton) -> Void
    private let emptyIcon = NSImageView()
    private let emptyLabel: NSTextField
    private let stackPile = StashPileView()
    private let countButton = StashShelfButton()
    private let contentGroup = NSStackView()
    private let dropCatcher = StashDropCatcher()
    /// hover 浮出的动作条（overlay：frame 定位，不入 Auto Layout 主链，不改布局——FG-4 空间防抖）
    private let floatBar = NSVisualEffectView()
    private let floatButtons = NSStackView()
    /// 拖拽投放高亮：accent 发丝内圈（frame 定位的 overlay 环）
    private let ringView = NSView()
    private var hoverTask: Task<Void, Never>?
    private var tracking: NSTrackingArea?

    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, localize: { L10n.t($0) }, accentColor: { Theme.accent }) { menu, sender in
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }
    }

    init(frame: NSRect = .zero, localize: @escaping (String) -> String,
         accentColor: @escaping () -> NSColor, presentMenu: @escaping (NSMenu, NSButton) -> Void) {
        self.localize = localize
        self.accentColor = accentColor
        self.presentMenu = presentMenu
        emptyLabel = NSTextField(labelWithString: localize("stash.empty"))
        super.init(frame: frame)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])

        emptyIcon.image = NSImage.officialSymbol("tray.and.arrow.down",
                                                 accessibility: localize("sidebar.stash"))
        emptyIcon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        emptyIcon.contentTintColor = .tertiaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 11)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.usesSingleLineMode = true
        emptyLabel.lineBreakMode = .byTruncatingTail

        // 计数药丸："N ⌄" / "名称 ⌄"（10% accent 浅底、tabular-nums）；点击=逐项管理菜单
        countButton.bezelStyle = .accessoryBarAction
        countButton.isBordered = false
        countButton.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        // 长文件名只压缩水平方向，保留扩展名和完整的菜单标题。
        countButton.cell?.usesSingleLineMode = true
        countButton.lineBreakMode = .byTruncatingMiddle
        countButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countButton.imagePosition = .imageTrailing
        countButton.image = NSImage.officialSymbol("chevron.down", accessibility: localize("stash.manage"))
        countButton.symbolConfiguration = .init(pointSize: 8, weight: .semibold)
        countButton.contentTintColor = .labelColor
        countButton.setActionName(localize("stash.manage"))
        countButton.target = self
        countButton.action = #selector(showManageMenu(_:))
        countButton.wantsLayer = true
        countButton.layer?.cornerRadius = 8

        // 牌堆列（堆 + 计数药丸）——常态唯一可见组，148pt 区内居中
        contentGroup.orientation = .vertical
        contentGroup.spacing = 4
        contentGroup.alignment = .centerX
        contentGroup.addArrangedSubview(stackPile)
        contentGroup.addArrangedSubview(countButton)

        for sub in [emptyIcon, emptyLabel, contentGroup] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            addSubview(sub)
        }

        // hover 浮条（overlay 材质 + 发丝框 + 阴影，五钮 20×20 间距 4：拷贝/移动/AirDrop/清空/更多）
        buildFloatBar()

        // accent 发丝内圈（拖拽悬停投放高亮；frame 定位）
        ringView.wantsLayer = true
        ringView.layer?.borderWidth = 1
        ringView.layer?.cornerRadius = 8
        ringView.isHidden = true
        addSubview(ringView)
        // accent 相关三处 layer 色（药丸底 / 投放环边框 / 环底）集中一次设置，
        // 并在主题广播 / 明暗切换时重解析——原先在 init 一次性取 cgColor，运行期改强调色/外观不刷新。
        applyAccentColors()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged),
                                               name: .nspaceThemeChanged, object: nil)

        // 顶层透明捕手（最后添加=z序最前）：拖放目标查找按注册视图进行、不受 hitTest 影响，
        // 单点全域接管；hitTest=nil 让点击/hover 穿透到按钮/牌堆
        dropCatcher.shelf = self
        dropCatcher.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dropCatcher)
        NSLayoutConstraint.activate([
            dropCatcher.topAnchor.constraint(equalTo: topAnchor),
            dropCatcher.bottomAnchor.constraint(equalTo: bottomAnchor),
            dropCatcher.leadingAnchor.constraint(equalTo: leadingAnchor),
            dropCatcher.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 148),
            // 空态：图标+文字整体居中（恒高区内视觉稳定）
            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor, constant: 12),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            emptyIcon.trailingAnchor.constraint(equalTo: emptyLabel.leadingAnchor, constant: -8),
            emptyIcon.centerYAnchor.constraint(equalTo: emptyLabel.centerYAnchor),
            // 96 + 4 + 16，居中后上下各留 16pt。单项和多项的管理区保持同一高度。
            contentGroup.centerXAnchor.constraint(equalTo: centerXAnchor),
            contentGroup.centerYAnchor.constraint(equalTo: centerYAnchor),
            contentGroup.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            stackPile.widthAnchor.constraint(equalToConstant: 112),
            stackPile.heightAnchor.constraint(equalToConstant: 96),
            countButton.heightAnchor.constraint(equalToConstant: 16),
            countButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
            countButton.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
        ])
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// accent 三处 layer 色集中设置（外观感知：controlAccentColor 随明暗解析）
    private func applyAccentColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = accentColor()
            countButton.layer?.backgroundColor = accent.withAlphaComponent(0.10).cgColor
            floatBar.layer?.borderColor = NSColor.separatorColor.cgColor
            ringView.layer?.borderColor = accent.cgColor
            ringView.layer?.backgroundColor = accent.withAlphaComponent(0.06).cgColor
        }
    }

    @objc private func themeChanged() { applyAccentColors() }

    /// 系统明暗切换：controlAccentColor 等外观相关色需重解析
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAccentColors()
    }

    /// hover 浮条（overlay：所有子钮 frame 由自身 Auto Layout 决定，但 floatBar 本身 frame 定位）
    private func buildFloatBar() {
        floatBar.material = .menu
        floatBar.blendingMode = .withinWindow
        floatBar.state = .active
        floatBar.wantsLayer = true
        floatBar.layer?.cornerRadius = 8
        floatBar.layer?.borderWidth = 1
        floatBar.shadow = {
            let s = NSShadow()
            s.shadowColor = NSColor.shadowColor.withAlphaComponent(0.28)
            s.shadowBlurRadius = 8
            s.shadowOffset = NSSize(width: 0, height: -1)
            return s
        }()
        floatBar.isHidden = true
        floatBar.translatesAutoresizingMaskIntoConstraints = true  // overlay：不入 Auto Layout 主链

        // 五钮：拷贝/移动/AirDrop/清空/更多（§6.1 官方符号；20×20）
        let specs: [(String, String?, String, Selector, Int)] = [
            ("doc.on.doc", nil, "stash.copyHere", #selector(performAction(_:)), StashAction.copyHere.tag),
            ("arrow.forward.square", nil, "stash.moveHere", #selector(performAction(_:)), StashAction.moveHere.tag),
            ("airdrop", "dot.radiowaves.left.and.right", "stash.airdrop", #selector(performAction(_:)), StashAction.airdrop.tag),
            ("trash", nil, "stash.clear", #selector(clearAll(_:)), 0),
            ("ellipsis.circle", nil, "stash.manage", #selector(showManageMenu(_:)), 0),
        ]
        for (symbol, fallback, key, action, tag) in specs {
            let button = StashShelfButton()
            let title = localize(key)
            button.bezelStyle = .accessoryBarAction
            button.image = NSImage.officialSymbol(symbol, fallback: fallback, accessibility: title)
            button.imagePosition = .imageOnly
            button.symbolConfiguration = .init(pointSize: 12, weight: .medium)
            button.isBordered = false
            button.contentTintColor = .secondaryLabelColor
            button.setActionName(title)
            button.target = self
            button.action = action
            button.tag = tag
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 20),
                button.heightAnchor.constraint(equalToConstant: 20),
            ])
            floatButtons.addArrangedSubview(button)
        }
        floatButtons.orientation = .horizontal
        floatButtons.alignment = .centerY
        floatButtons.spacing = 4
        floatButtons.translatesAutoresizingMaskIntoConstraints = false
        floatBar.addSubview(floatButtons)
        NSLayoutConstraint.activate([
            floatButtons.topAnchor.constraint(equalTo: floatBar.topAnchor, constant: 4),
            floatButtons.bottomAnchor.constraint(equalTo: floatBar.bottomAnchor, constant: -4),
            floatButtons.leadingAnchor.constraint(equalTo: floatBar.leadingAnchor, constant: 8),
            floatButtons.trailingAnchor.constraint(equalTo: floatBar.trailingAnchor, constant: -8),
        ])
        addSubview(floatBar)  // 加为子视图但 frame 定位（不入主链）
    }

    /// 控制器注入（幂等）：接管 onChange 驱动本区刷新
    func attach(_ controller: StashShelfController) {
        guard self.controller !== controller else { return }
        self.controller = controller
        controller.onChange = { [weak self] in self?.refresh() }
        controller.start()
    }

    // MARK: UISelfTest 度量入口（§6.3）
    /// 常态动作条隐藏（hover 才浮出）
    var actionBarHidden: Bool { floatBar.isHidden }
    /// 浮条为 overlay（frame 定位，不参与 Auto Layout 主链）
    var actionBarIsOverlay: Bool { floatBar.translatesAutoresizingMaskIntoConstraints }
    /// I-07 回归探针：填充态 contentGroup 相对本区中心的水平偏移（|·|≤2pt 视为居中）
    var contentGroupCenterOffsetX: CGFloat {
        guard !contentGroup.isHidden else { return 0 }
        layoutSubtreeIfNeeded()
        return contentGroup.frame.midX - bounds.midX
    }

    private func refresh() {
        let items = controller?.items ?? []
        let empty = items.isEmpty
        emptyIcon.isHidden = !empty
        emptyLabel.isHidden = !empty
        contentGroup.isHidden = empty
        if empty { hideFloatBar() }

        guard let controller, !empty else { return }
        let resolved: [(item: StashItem, url: URL?)] = items.map { ($0, controller.store.resolve($0)) }
        stackPile.configure(urls: resolved.map(\.url), localize: localize)
        stackPile.onDragAll = { [weak self] in self?.allResolvedURLs() ?? [] }
        // 单项显示名称，多项显示数量（QSpace 惯例）
        if resolved.count == 1 {
            countButton.title = resolved[0].url?.lastPathComponent ?? localize("stash.missing")
        } else {
            countButton.title = String(resolved.count)
        }
        countButton.setAccessibilityValue(countButton.title)
    }

    private func allResolvedURLs() -> [URL] {
        guard let controller else { return [] }
        return controller.items.compactMap { controller.store.resolve($0) }
    }

    // MARK: overlay 定位（浮条只覆盖牌堆下沿，管理按钮始终露出）

    override func layout() {
        super.layout()
        ringView.frame = bounds.insetBy(dx: 4, dy: 4)
        let barSize = floatBar.fittingSize
        let w = max(barSize.width, 132)
        let h = max(barSize.height, 28)
        let manage = countButton.convert(countButton.bounds, to: self)
        floatBar.frame = NSRect(x: (bounds.width - w) / 2,
                                y: manage.maxY + 4,
                                width: w, height: h)
    }

    // MARK: hover-reveal（悬停 150ms 浮出，移出即隐；拖拽期间不浮出）

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        scheduleFloatBar()
    }

    override func mouseExited(with event: NSEvent) {
        hideFloatBar()
    }

    private func scheduleFloatBar() {
        hoverTask?.cancel()
        guard !contentGroup.isHidden, ringView.isHidden else { return }
        hoverTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, !contentGroup.isHidden, ringView.isHidden else { return }
            floatBar.isHidden = false
        }
    }

    private func hideFloatBar() {
        hoverTask?.cancel()
        hoverTask = nil
        floatBar.isHidden = true
    }

    // MARK: "N ⌄" 条目管理菜单

    @objc private func showManageMenu(_ sender: NSButton) {
        guard let controller, !controller.items.isEmpty else { return }
        let menu = NSMenu()
        for item in controller.items {
            let url = controller.store.resolve(item)
            let row = NSMenuItem(title: url?.lastPathComponent ?? localize("stash.missing"),
                                 action: nil, keyEquivalent: "")
            if let url {
                let icon = NSWorkspace.shared.icon(forFile: url.path)
                icon.size = NSSize(width: 16, height: 16)
                row.image = icon
            }
            let sub = NSMenu()
            let remove = sub.addItem(withTitle: localize("stash.remove"),
                                     action: #selector(removeOne(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = item.id
            row.submenu = sub
            menu.addItem(row)
        }
        menu.addItem(.separator())
        // 从计数按钮用键盘打开时，也可执行浮条上的命令，无需先悬停。
        for action in [StashAction.copyHere, .moveHere, .airdrop] {
            let item = menu.addItem(withTitle: localize(action.titleKey),
                                    action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = action.tag
        }
        menu.addItem(.separator())
        let clear = menu.addItem(withTitle: localize("stash.clear"),
                                 action: #selector(clearAll(_:)), keyEquivalent: "")
        clear.target = self
        presentMenu(menu, sender)
    }

    @objc private func removeOne(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        controller?.remove(ids: [id])
    }

    // MARK: 操作（浮条图标钮）

    @objc private func performAction(_ sender: NSButton) {
        guard let action = StashAction.from(tag: sender.tag) else { return }
        controller?.perform(action)
    }

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        guard let action = StashAction.from(tag: sender.tag) else { return }
        controller?.perform(action)
    }

    @objc private func clearAll(_ sender: Any?) {
        controller?.clearAll()
    }

    // MARK: 整区投放目标（文件与目录都收；子视图统一转发到这三个方法）

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 挂进 sidebar 视觉层级后重注册，防外层容器重建吞掉注册
        registerForDraggedTypes([.fileURL])
    }

    func dropHighlight(_ on: Bool) {
        // 拖拽悬停：隐浮条，显 accent 发丝内圈（原位反馈，不改布局）
        if on { hideFloatBar() }
        ringView.isHidden = !on
    }

    func dropOperation(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let has = sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return has ? .copy : []
    }

    func acceptDrop(_ sender: any NSDraggingInfo) -> Bool {
        dropHighlight(false)
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
            !urls.isEmpty else { return false }
        controller?.add(urls)
        return true
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let op = dropOperation(sender)
        dropHighlight(op != [])
        return op
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        dropOperation(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dropHighlight(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        dropHighlight(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        acceptDrop(sender)
    }
}

extension StashAction {
    var tag: Int {
        switch self {
        case .copyHere: 1
        case .moveHere: 2
        case .airdrop: 3
        }
    }

    static func from(tag: Int) -> StashAction? {
        switch tag {
        case 1: .copyHere
        case 2: .moveHere
        case 3: .airdrop
        default: nil
        }
    }
}

/// 牌堆视图：最多 3 层图标错位堆叠（最新在顶）；拖动 = 整摞文件一起拖出
@MainActor
private final class StashPileView: NSView {
    private var layers: [NSImageView] = []
    /// 拖拽时取整摞 URL（延迟解析保持最新）
    var onDragAll: (() -> [URL])?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])  // 牌堆区域的投放转发给专区（防子视图遮蔽父级）
        for _ in 0..<3 {
            let iv = NSImageView()
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.unregisterDraggedTypes()      // 图像视图绝不自收拖放
            iv.translatesAutoresizingMaskIntoConstraints = false
            addSubview(iv)
            layers.append(iv)
        }
    }

    private var shelf: StashShelfView? { superview?.superview as? StashShelfView }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let op = shelf?.dropOperation(sender) ?? []
        shelf?.dropHighlight(op != [])
        return op
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        shelf?.dropOperation(sender) ?? []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        shelf?.dropHighlight(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        shelf?.acceptDrop(sender) ?? false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    override func layout() {
        super.layout()
        // 错位堆叠：底层往左上偏 4pt/层，顶层居中。
        let size: CGFloat = 80
        let visibleLayers = layers.filter { !$0.isHidden }
        for (pos, iv) in visibleLayers.enumerated() {
            let depth = CGFloat(visibleLayers.count - 1 - pos)  // 顶层（最后）depth=0
            iv.frame = NSRect(x: (bounds.width - size) / 2 - depth * 4,
                              y: (bounds.height - size) / 2 + depth * 4 - 4,
                              width: size, height: size)
        }
    }

    /// urls 顺序 = 入架顺序；取最后 3 个，最新在顶层
    func configure(urls: [URL?], localize: (String) -> String) {
        let tail = urls.suffix(3)
        for (i, iv) in layers.enumerated() {
            let idx = tail.count - (layers.count - i)  // 对齐尾部
            if idx >= 0, let url = Array(tail)[idx] {
                let img = NSWorkspace.shared.icon(forFile: url.path)
                img.size = NSSize(width: 80, height: 80)
                iv.image = img
                iv.isHidden = false
            } else if idx >= 0 {
                iv.image = NSImage.officialSymbol("questionmark.square.dashed",
                                                  accessibility: localize("stash.missing"))
                iv.isHidden = false
            } else {
                iv.isHidden = true
            }
        }
        needsLayout = true
        toolTip = localize("stash.dragHint")
    }

    // 拖动牌堆 = 整摞拖出（每项一个 NSDraggingItem，帧错位成堆叠视觉）
    override func mouseDragged(with event: NSEvent) {
        let urls = onDragAll?() ?? []
        guard !urls.isEmpty else { return }
        let items = urls.enumerated().map { (i, url) -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            let offset = CGFloat(min(i, 3)) * 5
            item.setDraggingFrame(NSRect(x: bounds.midX - 32 + offset, y: bounds.midY - 32 + offset,
                                         width: 64, height: 64), contents: icon)
            return item
        }
        beginDraggingSession(with: items, event: event, source: self)
    }
}

extension StashPileView: NSDraggingSource {
    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .move, .generic]
    }
}


/// 暂存架拖放捕手：盖满专区、注册 fileURL；普通鼠标事件穿透（hitTest=nil），
/// 拖放目标查找按注册视图进行、不受 hitTest 影响——单点接管根治子视图吞冒泡
@MainActor
final class StashDropCatcher: NSView {
    weak var shelf: StashShelfView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let op = shelf?.dropOperation(sender) ?? []
        shelf?.dropHighlight(op != [])
        return op
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        shelf?.dropOperation(sender) ?? []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        shelf?.dropHighlight(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        shelf?.dropHighlight(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        shelf?.acceptDrop(sender) ?? false
    }
}
