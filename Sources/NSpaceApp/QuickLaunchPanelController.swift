import AppKit
import SessionStore

/* Localizable.strings — key | zh-Hans | en
menu.quickLaunch | 快捷启动… | Quick Launch…
quickLaunch.title | 快捷启动 | Quick Launch
quickLaunch.filter | 按名称或路径筛选启动项 | Filter by name or path
quickLaunch.empty | 点“添加”选择应用、文件、文件夹或工作区。 | Use Add to choose apps, files, folders, or workspaces.
quickLaunch.hint | 上下键选择，回车打开，Esc 关闭 | Use arrow keys to select, Return to open, Esc to close
quickLaunch.add | 添加 | Add
quickLaunch.pick | 选择应用、文件或文件夹… | Choose Apps, Files, or Folders…
quickLaunch.workspace | 工作区 | Workspace
quickLaunch.remove | 从快捷启动移除，保留原文件 | Remove from Quick Launch and keep the original
quickLaunch.up | 上移 | Move Up
quickLaunch.down | 下移 | Move Down
quickLaunch.checking | 正在检查启动项… | Checking items…
quickLaunch.unsupported | 不支持脚本、可执行文件或链接 | Scripts, executables and links aren’t supported
quickLaunch.workspaceUnavailable | 当前窗格中找不到唯一匹配的工作区 | No unique matching workspace in this pane
quickLaunch.unavailable | 目标已更改或无法访问，请重新添加 | Item changed or unavailable. Add it again.
quickLaunch.openFailed | 无法打开，请检查目标或默认应用 | Can’t open item. Check the target or default app.
*/

/// 面板内的导航键。保持输入焦点，允许上下选中后接着输入，组字时全部交还输入法。
private final class QuickLaunchPanel: NSPanel {
    weak var launcher: QuickLaunchPanelController?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           (firstResponder as? NSTextView)?.hasMarkedText() != true,
           let launcher, launcher.handleKey(event.keyCode) { return }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

@MainActor
final class QuickLaunchPanelController: NSObject, NSWindowDelegate, NSSearchFieldDelegate,
                                        NSTableViewDelegate, NSTableViewDataSource, NSMenuDelegate {
    typealias Save = ([[String: String]]) throws -> Void
    static let shared = QuickLaunchPanelController()
    private let panel = QuickLaunchPanel(contentRect: NSRect(x: 0, y: 0, width: 552, height: 416),
                                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let search = NSSearchField()
    private let table = NSTableView()
    private let empty = NSTextField(labelWithString: "")
    private let add = NSPopUpButton(frame: .zero, pullsDown: true)
    private let remove = NSButton()
    private let up = NSButton()
    private let down = NSButton()
    private let status = NSTextField(labelWithString: "")
    private let open = NSButton()

    private var list = QuickLaunchList(records: [])
    private var rows: [QuickLaunchItem] = []
    private var workspaces: [Int: QuickLaunchItem] = [:]
    private var actions: QuickLaunchActions?
    private var onChange: Save?
    private var launching: QuickLaunchItem?
    private var reloading = false
    private(set) var task: Task<Void, Never>?
    var window: NSWindow { panel }

    override init() {
        super.init()
        panel.title = L10n.t("quickLaunch.title")
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.delegate = self
        panel.launcher = self
        buildContent()
    }

    /// 保存失败时宿主抛错。兼容旧宿主提前返回的情况，在面板提交前读回核对。
    func show(for owner: MainWindowController, records: [[String: String]],
              workspaceID: KeyPath<SessionTab, UUID?>? = nil,
              onChange: @escaping Save) {
        guard panel.attachedSheet == nil else { return }
        var actions = QuickLaunchActions(workspaces: { [weak owner] in
            guard let owner, owner.window?.isVisible == true else { return [] }
            owner.grid.syncActiveWorkspace()
            return owner.workspaces.snapshot.tabs.map { pane in
                (workspaceID.flatMap { pane.tab[keyPath: $0] }, pane.tab.path)
            }
        }, switchWorkspace: { [weak owner] index in
            guard let owner else { return false }
            owner.switchWorkspace(to: index)
            owner.window?.makeKeyAndOrderFront(nil)
            owner.grid.activePane.focusFileView()
            return true
        }, navigate: { [weak owner] url in
            guard let owner, owner.window?.isVisible == true else { return false }
            owner.navigate(to: url)
            owner.window?.makeKeyAndOrderFront(nil)
            owner.grid.activePane.focusFileView()
            return true
        }, open: { NSWorkspace.shared.open($0) })
        actions.otherWorkspaceIDs = { [weak owner] in
            guard let owner, workspaceID != nil else { return [] }
            var ids = QuickLaunchActions.workspaceIDs(in: owner.workspaceSnapshot(),
                                                      excludingPane: owner.grid.activePaneIndex)
            // 只认 AppDelegate 仍持有的主窗口，包含最小化窗口和收起的窗格。
            if let delegate = NSApp.delegate as? AppDelegate {
                for window in NSApp.windows {
                    guard let other = delegate.mainWindowController(for: window), other !== owner else { continue }
                    ids.formUnion(QuickLaunchActions.workspaceIDs(in: other.workspaceSnapshot()))
                }
            }
            return ids
        }
        configure(records: records, actions: actions, readBack: { Preferences.quickLaunchItems }, onChange: onChange)
        if let window = owner.window {
            let origin = NSPoint(x: window.frame.midX - panel.frame.width / 2,
                                 y: window.frame.midY - panel.frame.height / 2)
            let frame = NSRect(origin: origin, size: panel.frame.size)
            panel.setFrame(panel.constrainFrameRect(frame, to: window.screen), display: false)
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(search)
    }

    func configure(records: [[String: String]], actions: QuickLaunchActions,
                   readBack: (() -> [[String: String]])? = nil,
                   onChange: @escaping Save) {
        task?.cancel()
        task = nil
        launching = nil
        self.actions = actions
        self.onChange = { proposed in
            try onChange(proposed)
            if let readBack, readBack() != proposed { throw CocoaError(.fileWriteUnknown) }
        }
        workspaces = records.contains { $0["kind"] == "workspace" } ? actions.availableWorkspaces() : [:]
        list = QuickLaunchList(records: records, workspaces: workspaces)
        search.stringValue = ""
        reload()
    }

    func windowWillClose(_ notification: Notification) {
        task?.cancel()
        task = nil
        launching = nil
        actions = nil
        onChange = nil
    }

    private var selection: QuickLaunchItem? {
        rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
    }

    fileprivate func handleKey(_ code: UInt16) -> Bool {
        if code == 53 { panel.performClose(nil); return true }
        guard let responder = panel.firstResponder,
              responder === table || responder === search.currentEditor() else { return false }
        switch code {
        case 125, 126:
            select(row: table.selectedRow + (code == 125 ? 1 : -1))
        case 36, 76:
            launch()
        default: return false
        }
        return true
    }

    private func select(row: Int) {
        guard !rows.isEmpty else { table.deselectAll(nil); return }
        let index = min(max(0, row), rows.count - 1)
        table.selectRowIndexes([index], byExtendingSelection: false)
        table.scrollRowToVisible(index)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if list.items.contains(where: { $0.kind == .workspace }) { refreshWorkspaces() }
    }

    func controlTextDidChange(_ obj: Notification) {
        cancelLaunch()
        reload()
    }

    private func refreshWorkspaces(_ snapshot: [Int: QuickLaunchItem]? = nil) {
        guard let actions else { return }
        let live = snapshot ?? actions.availableWorkspaces()
        guard live != workspaces else { return }
        let previous = selection
        workspaces = live
        list = QuickLaunchList(records: list.items.map(\.record), workspaces: live)
        reload(selecting: previous, fallback: nil)
    }

    private func reload(selecting item: QuickLaunchItem? = nil, fallback: Int? = 0) {
        reloading = true
        rows = list.matching(search.stringValue)
        table.reloadData()
        // 同一工作区换目录仍保留选中。若新路径不再匹配过滤条件，不跳到无关项。
        let row = item.flatMap { rows.firstIndex(where: $0.identifies) } ?? fallback
        if let row { select(row: row) } else { table.deselectAll(nil) }
        empty.stringValue = L10n.t(list.items.isEmpty ? "quickLaunch.empty" : "search.empty")
        empty.isHidden = !rows.isEmpty
        reloading = false
        selectionChanged()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !reloading { selectionChanged() }
    }

    private func selectionChanged() {
        if let launching, launching != selection { cancelLaunch() }
        updateControls()
    }

    /// 上下键、鼠标和筛选都可以取代正在检查的目标，不能取消独立的批量添加。
    private func cancelLaunch() {
        guard launching != nil else { return }
        task?.cancel()
        task = nil
        launching = nil
    }

    private func updateControls(error: String? = nil) {
        let ready = task == nil
        let selected = ready && selection != nil
        let movable = selected && search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        add.isEnabled = ready
        remove.isEnabled = selected
        up.isEnabled = movable && table.selectedRow > 0
        down.isEnabled = movable && table.selectedRow < rows.count - 1
        open.isEnabled = selected
        status.textColor = error == nil ? .secondaryLabelColor : .systemRed
        status.stringValue = error ?? L10n.t(ready ? "quickLaunch.hint" : "quickLaunch.checking")
        status.toolTip = status.stringValue
    }

    @objc private func launch() {
        guard task == nil, let selection, let actions else { return }
        if selection.kind == .workspace {
            refreshWorkspaces()
            guard self.selection == selection else {
                updateControls(error: L10n.t("quickLaunch.workspaceUnavailable"))
                return
            }
        }
        launching = selection
        task = Task { [weak self] in
            do {
                try await actions.launch(selection) { live in
                    // 磁盘检查期间发生移位，先更新编号，再把同一快照的下标交给窗口。
                    self?.refreshWorkspaces(live)
                }
                guard !Task.isCancelled else { return }
                self?.panel.close()
            } catch {
                guard !Task.isCancelled else { return }
                self?.task = nil
                self?.launching = nil
                if selection.kind == .workspace { self?.refreshWorkspaces() }
                self?.updateControls(error: Self.message(for: error))
            }
        }
        updateControls()
    }

    private static func message(for error: Error) -> String {
        switch error as? QuickLaunchError {
        case .unsupported: L10n.t("quickLaunch.unsupported")
        case .workspaceUnavailable: L10n.t("quickLaunch.workspaceUnavailable")
        case .openFailed: L10n.t("quickLaunch.openFailed")
        default: L10n.t("quickLaunch.unavailable")
        }
    }

    @objc private func doubleClick() {
        guard table.clickedRow >= 0, table.clickedRow == table.selectedRow else { return }
        launch()
    }

    // MARK: 管理

    func menuNeedsUpdate(_ menu: NSMenu) {
        // 保留 pull-down 的按钮标题和文件选择器入口，每次展开时重新获取可添加的工作区。
        while menu.numberOfItems > 2 { menu.removeItem(at: 2) }
        guard actions != nil else { return }
        refreshWorkspaces()
        let available = workspaces.filter { !list.items.contains($0.value) }
        guard !available.isEmpty else { return }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: L10n.t("quickLaunch.workspace")))
        for (index, item) in available.sorted(by: { $0.key < $1.key }) {
            let entry = menu.addItem(withTitle: "\(index + 1). \(item.path)",
                                     action: #selector(addWorkspace(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = item
            entry.toolTip = item.path
        }
    }

    @objc private func addWorkspace(_ sender: NSMenuItem) {
        guard task == nil, let item = sender.representedObject as? QuickLaunchItem else { return }
        refreshWorkspaces()
        guard workspaces.values.contains(item) else {
            updateControls(error: L10n.t("quickLaunch.workspaceUnavailable"))
            return
        }
        inspectAndAdd([item.url], workspace: item)
    }

    @objc private func pickFiles() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = true
        picker.canCreateDirectories = false
        picker.allowsMultipleSelection = true
        picker.resolvesAliases = false
        picker.treatsFilePackagesAsDirectories = false
        picker.prompt = L10n.t("quickLaunch.add")
        picker.beginSheetModal(for: panel) { [weak self] result in
            guard result == .OK else { return }
            self?.addURLs(picker.urls)
        }
    }

    func addURLs(_ urls: [URL]) {
        inspectAndAdd(urls, workspace: nil)
    }

    private func inspectAndAdd(_ urls: [URL], workspace: QuickLaunchItem?) {
        guard task == nil, !urls.isEmpty else { return }
        task = Task { [weak self] in
            var items: [QuickLaunchItem] = []
            var failure: Error?
            for url in urls {
                guard !Task.isCancelled else { return }
                do { items.append(try await QuickLaunchItem.inspect(url)) }
                catch { failure = error }
            }
            guard !Task.isCancelled, let self else { return }
            task = nil
            if let workspace, failure == nil {
                refreshWorkspaces()
                guard items.first?.kind == .folder, workspaces.values.contains(workspace) else {
                    updateControls(error: L10n.t("quickLaunch.workspaceUnavailable"))
                    return
                }
                items = [workspace]
            }
            if !items.isEmpty, !append(items) { return }
            if let failure { updateControls(error: Self.message(for: failure)) }
        }
        updateControls()
    }

    /// 先保存候选副本；失败时列表、筛选、选中和后续编辑的基线均不变。
    private func commit(_ edit: (inout QuickLaunchList) -> Void) -> Bool {
        guard let onChange else { return false }
        var proposed = list
        edit(&proposed)
        guard proposed.items != list.items else { return true }
        do {
            try onChange(proposed.items.map(\.record))
            list = proposed
            return true
        } catch {
            updateControls(error: error.localizedDescription)
            return false
        }
    }

    private func append(_ items: [QuickLaunchItem]) -> Bool {
        guard let first = items.first, commit({ $0.add(items) }) else { return false }
        search.stringValue = ""
        reload(selecting: first)
        panel.makeFirstResponder(search)
        return true
    }

    @objc private func removeSelection() {
        guard let selection, remove.isEnabled else { return }
        let row = table.selectedRow
        guard commit({ $0.remove(selection) }) else { return }
        reload(fallback: row)
    }

    @objc private func moveSelection(_ sender: NSButton) {
        guard let selection, sender.isEnabled else { return }
        guard commit({ $0.move(selection, by: sender === up ? -1 : 1) }) else { return }
        reload(selecting: selection)
    }
}

// MARK: 原生列表与操作栏

extension QuickLaunchPanelController {
    private func buildContent() {
        guard let root = panel.contentView else { return }
        search.placeholderString = L10n.t("quickLaunch.filter")
        search.setAccessibilityLabel(search.placeholderString)
        search.delegate = self
        search.sendsSearchStringImmediately = true
        panel.initialFirstResponder = search

        table.style = .plain
        table.headerView = nil
        table.rowHeight = 28
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (id, width) in [("target", 208), ("path", 312)] {
            let column = NSTableColumn(identifier: .init(id))
            column.width = CGFloat(width)
            table.addTableColumn(column)
        }
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(doubleClick)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center

        add.addItem(withTitle: L10n.t("quickLaunch.add"))
        add.menu?.addItem(withTitle: L10n.t("quickLaunch.pick"), action: #selector(pickFiles), keyEquivalent: "").target = self
        add.menu?.delegate = self
        add.toolTip = L10n.t("quickLaunch.empty")
        add.controlSize = .small
        for (button, symbol, key) in [(remove, "minus", "quickLaunch.remove"),
                                      (up, "chevron.up", "quickLaunch.up"),
                                      (down, "chevron.down", "quickLaunch.down")] {
            let title = L10n.t(key)
            button.image = NSImage.officialSymbol(symbol, accessibility: title)
            button.symbolConfiguration = .init(pointSize: 13, weight: .regular)
            button.isBordered = false
            button.bezelStyle = .accessoryBarAction
            button.imagePosition = .imageOnly
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.target = self
            button.action = button === remove ? #selector(removeSelection) : #selector(moveSelection(_:))
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        open.title = L10n.t("menu.open")
        open.bezelStyle = .rounded
        open.target = self
        open.action = #selector(launch)
        status.font = .systemFont(ofSize: 11)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bar = NSStackView(views: [add, remove, up, down, status, open])
        bar.spacing = 4
        bar.setCustomSpacing(12, after: down)
        let top = NSBox()
        let bottom = NSBox()
        top.boxType = .separator
        bottom.boxType = .separator
        for view in [search, top, scroll, empty, bottom, bar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            top.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 12),
            top.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: search.widthAnchor),
            bottom.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            bottom.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.topAnchor.constraint(equalTo: bottom.bottomAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8)
        ])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, rows.indices.contains(row) else { return nil }
        let item = rows[row]
        if id.rawValue == "target" {
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NameCellView ?? NameCellView(identifier: id)
            // 使用类型符号；绘制、过滤和滚动列表均不访问真实文件或唤醒离线卷。
            let (symbol, key) = switch item.kind {
            case .application: ("app", "sidebar.applications")
            case .file: ("doc", "kind.document")
            case .folder: ("folder", "kind.folder")
            case .workspace: ("rectangle.on.rectangle", "quickLaunch.workspace")
            }
            let label = L10n.t(key)
            if let icon = NSImage.officialSymbol(symbol, fallback: "doc", accessibility: label) {
                let index = workspaces.first { $0.value == item }?.key
                let name = index.map { "\($0 + 1). \(item.name)" } ?? item.name
                cell.configure(icon: icon, name: name, dimmed: item.kind == .workspace && index == nil)
            }
            cell.toolTip = label
            return cell
        }
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? TextCellView ?? TextCellView(identifier: id)
        cell.configure(item.path, alignment: .left)
        cell.textField?.lineBreakMode = .byTruncatingMiddle
        cell.toolTip = item.path
        return cell
    }
}
