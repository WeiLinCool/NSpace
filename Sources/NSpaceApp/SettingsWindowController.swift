import AppKit

/// 设置窗口（⌘,）：通用、快捷键、插件页和替代 Finder。
/// 原则：所有可配置项集中于此（Preferences/KeyBindings 外部化，零硬编码散落）。
@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController(pages: SettingsPages.extraPages)

    private let statusLabel = NSTextField(wrappingLabelWithString: "")

    init(pages: [any SettingsPage]) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.contentMinSize = NSSize(width: 720, height: 520)
        window.title = L10n.t("settings.title")
        window.center()
        super.init(window: window)
        buildUI(pages: pages)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    private let searchField = NSSearchField()
    private let resultsTable = NSTableView()
    private let resultsScroll = NSScrollView()
    private let noResults = NSTextField(labelWithString: L10n.t("search.empty"))
    private var resultsHeight: NSLayoutConstraint!
    private weak var tabsRef: NSTabView?
    private var searchIndex: [SettingsSearch.Hit] = []
    private var currentQuery = ""
    private var hits: [SettingsSearch.Hit] = []

    override func showWindow(_ sender: Any?) {
        refreshFinderState()
        refreshRevealState()
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(nil)
    }

    private func buildUI(pages: [any SettingsPage]) {
        let tabs = NSTabView()
        tabs.translatesAutoresizingMaskIntoConstraints = false

        let general = NSTabViewItem(identifier: "general")
        general.label = L10n.t("settings.tab.general")
        general.view = buildGeneralTab()
        tabs.addTabViewItem(general)

        let keys = NSTabViewItem(identifier: "keys")
        keys.label = L10n.t("settings.tab.shortcuts")
        keys.view = buildShortcutsTab()
        tabs.addTabViewItem(keys)

        for (i, page) in pages.enumerated() {
            let item = NSTabViewItem(identifier: "extra\(i)")
            item.label = L10n.t(page.pageTitleKey)
            item.view = scrollablePage(page.makeView())
            tabs.addTabViewItem(item)
        }

        let finder = NSTabViewItem(identifier: "finder")
        finder.label = L10n.t("settings.finderSection")
        finder.view = buildFinderTab()
        tabs.addTabViewItem(finder)

        // 顶部设置项搜索：索引从**已装配的视图树**里现取，所以永远等于界面本身
        tabsRef = tabs
        searchField.placeholderString = L10n.t("settings.search.placeholder")
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.target = self
        searchField.delegate = self
        searchField.action = #selector(searchChanged(_:))
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false

        resultsTable.headerView = nil
        resultsTable.style = .inset
        resultsTable.rowHeight = 24
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("hit"))
        col.resizingMask = .autoresizingMask
        col.isEditable = false
        resultsTable.addTableColumn(col)
        resultsTable.dataSource = self
        resultsTable.delegate = self
        resultsTable.target = self
        resultsTable.action = #selector(resultClicked(_:))
        resultsScroll.documentView = resultsTable
        resultsScroll.hasVerticalScroller = true
        resultsScroll.borderType = .bezelBorder
        resultsScroll.translatesAutoresizingMaskIntoConstraints = false
        resultsScroll.isHidden = true
        noResults.textColor = .secondaryLabelColor
        noResults.translatesAutoresizingMaskIntoConstraints = false
        noResults.isHidden = true

        let content = NSView()
        content.addSubview(searchField)
        content.addSubview(tabs)
        content.addSubview(resultsScroll)
        content.addSubview(noResults)
        resultsHeight = resultsScroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),

            resultsScroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 4),
            resultsScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            resultsScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            resultsHeight,
            noResults.leadingAnchor.constraint(equalTo: resultsScroll.leadingAnchor, constant: 4),
            noResults.centerYAnchor.constraint(equalTo: resultsScroll.centerYAnchor),

            tabs.topAnchor.constraint(equalTo: resultsScroll.bottomAnchor, constant: 8),
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            tabs.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        window?.contentView = content
        window?.initialFirstResponder = searchField
        // 索引在装配之后建一次（各页 makeView 已经跑过，视图树是完整的）
        searchIndex = SettingsSearch.index(tabs)
    }

    // MARK: 设置项搜索

    @objc private func searchChanged(_ sender: Any?) {
        guard searchField.stringValue != currentQuery else { return }
        applySearch(searchField.stringValue)
    }

    /// internal：自测直接驱动它，不合成键盘事件
    func applySearch(_ query: String) {
        currentQuery = query
        let empty = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        hits = SettingsSearch.matches(query, in: searchIndex)
        resultsTable.deselectAll(nil)
        resultsTable.reloadData()
        if window?.firstResponder === resultsTable { window?.makeFirstResponder(searchField) }
        resultsScroll.isHidden = hits.isEmpty
        noResults.isHidden = empty || !hits.isEmpty
        // inset 表上下留白和边框也要占位，避免最后一行只露一半。
        resultsHeight.constant = hits.isEmpty ? (empty ? 0 : 24)
            : CGFloat(min(hits.count, 6)) * resultsTable.rowHeight + 12
        if !hits.isEmpty { resultsTable.scrollRowToVisible(0) }
    }

    private func confirmResult() {
        jumpToResult(max(0, resultsTable.selectedRow))
    }

    private func cancelSearch() {
        searchField.stringValue = ""
        applySearch("")
        window?.makeFirstResponder(searchField)
    }

    // 仅处理结果表或页面控件沿响应链交还的按键；文本编辑和录制仍由控件优先处理。
    override func keyDown(with event: NSEvent) {
        if !hits.isEmpty, let control = window?.firstResponder as? NSControl,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if control === resultsTable && (event.keyCode == 36 || event.keyCode == 76) {
                confirmResult()
                return
            }
            if event.keyCode == 53 {
                cancelSearch()
                return
            }
        }
        super.keyDown(with: event)
    }

    @objc private func resultClicked(_ sender: Any?) {
        let row = resultsTable.clickedRow >= 0 ? resultsTable.clickedRow : resultsTable.selectedRow
        jumpToResult(row)
    }

    /// internal：自测直接驱动（切页 + 滚到可见 + 闪高亮）
    @discardableResult
    func jumpToResult(_ row: Int) -> Bool {
        guard hits.indices.contains(row), !hits[row].view.isHiddenOrHasHiddenAncestor,
              let tabs = tabsRef else { return false }
        SettingsSearch.reveal(hits[row], in: tabs, fallback: searchField)
        return true
    }

    // ---- 自测通道（I-65）----
    var uiTestSearchIndexCount: Int { searchIndex.count }
    var uiTestSearchResultCount: Int { hits.count }
    var uiTestSearchResultsVisible: Bool { !resultsScroll.isHidden }
    var uiTestSelectedTabIndex: Int {
        guard let tabs = tabsRef, let sel = tabs.selectedTabViewItem else { return -1 }
        return tabs.indexOfTabViewItem(sel)
    }
    var uiTestSearchIndexTexts: [String] { searchIndex.map(\.text) }
    /// 自测切页（跳转断言要先切到别的页，否则本来就在那页会真空通过）
    func uiTestSelectTab(_ i: Int) {
        guard let tabs = tabsRef, tabs.tabViewItems.indices.contains(i) else { return }
        tabs.selectTabViewItem(at: i)
    }
    func uiTestSearchResultTabIndex(_ row: Int) -> Int {
        hits.indices.contains(row) ? hits[row].tabIndex : -1
    }

    // MARK: 通用页（Preferences 外部化项全暴露）

    private func popupRow(_ titleKey: String, options: [(tag: Int, title: String)],
                          selectedTag: Int, action: Selector) -> NSView {
        let label = NSTextField(labelWithString: L10n.t(titleKey))
        label.font = .systemFont(ofSize: 12)
        let popup = NSPopUpButton()
        for o in options {
            popup.addItem(withTitle: o.title)
            popup.lastItem?.tag = o.tag
        }
        popup.selectItem(withTag: selectedTag)
        popup.target = self
        popup.action = action
        let row = NSStackView(views: [label, popup])
        row.orientation = .horizontal
        row.spacing = 8
        label.widthAnchor.constraint(equalToConstant: 152).isActive = true
        return row
    }

    private func checkRow(_ titleKey: String, checked: Bool, action: Selector) -> NSButton {
        let b = NSButton(checkboxWithTitle: L10n.t(titleKey), target: self, action: action)
        b.state = checked ? .on : .off
        b.font = .systemFont(ofSize: 12)
        return b
    }

    private func buildGeneralTab() -> NSView {
        let layoutRow = popupRow("settings.defaultLayout",
            options: PaneLayout.allCases.map { ($0.rawValue, $0.localizedName) },
            selectedTag: Preferences.defaultLayoutRaw,
            action: #selector(defaultLayoutChanged(_:)))
        let viewRow = popupRow("settings.defaultView",
            options: [(0, L10n.t("menu.viewAsIcons")), (1, L10n.t("menu.viewAsList")), (2, L10n.t("menu.viewAsColumns"))],
            selectedTag: Preferences.defaultViewModeRaw,
            action: #selector(defaultViewChanged(_:)))
        let termRow = popupRow("settings.terminal",
            options: Preferences.terminalOptions.enumerated().map { ($0.offset, L10n.t($0.element.nameKey)) },
            selectedTag: Preferences.terminalOptions.firstIndex { $0.id == Preferences.terminalChoice } ?? 0,
            action: #selector(terminalChanged(_:)))

        let hidden = checkRow("settings.showHidden", checked: Preferences.showHiddenByDefault,
                              action: #selector(showHiddenChanged(_:)))
        let folders = checkRow("settings.foldersFirst", checked: Preferences.foldersFirst,
                               action: #selector(foldersFirstChanged(_:)))

        let note = NSTextField(wrappingLabelWithString: L10n.t("settings.applyNote"))
        note.font = .systemFont(ofSize: 11)
        note.textColor = .tertiaryLabelColor

        // I-14：默认书签种子可删可恢复——恢复按钮补齐缺失种子（按路径去重，不动用户书签）
        let restoreSeeds = NSButton(title: L10n.t("settings.restoreSeeds"), target: self,
                                    action: #selector(restoreDefaultSeeds))
        restoreSeeds.bezelStyle = .push

        // M22：热更新——自动检查开关 + 手动"检查更新"按钮（有新版走徽章流程）
        let autoUpdate = checkRow("settings.autoCheckUpdates", checked: Preferences.autoCheckUpdates,
                                  action: #selector(autoCheckUpdatesChanged(_:)))
        let autoDownload = checkRow("settings.autoDownloadUpdates", checked: Preferences.autoDownloadUpdates,
                                    action: #selector(autoDownloadUpdatesChanged(_:)))
        let checkUpdate = NSButton(title: L10n.t("settings.checkForUpdates"), target: self,
                                   action: #selector(checkForUpdates))
        checkUpdate.bezelStyle = .push

        // M24：全局呼出/隐藏热键（Carbon，无需辅助功能权限；替代 Raycast 桥接）
        let hotkeyLabel = NSTextField(labelWithString: L10n.t("settings.globalHotkey"))
        hotkeyLabel.font = .systemFont(ofSize: 12)
        hotkeyLabel.widthAnchor.constraint(equalToConstant: 152).isActive = true
        let hotkeyRecorder = SystemHotkeyRecorderButton()
        hotkeyRecorder.setAccessibilityLabel(hotkeyLabel.stringValue)
        let hotkeyRow = NSStackView(views: [hotkeyLabel, hotkeyRecorder])
        hotkeyRow.orientation = .horizontal
        hotkeyRow.spacing = 8
        let hotkeyNote = NSTextField(wrappingLabelWithString: L10n.t("settings.globalHotkey.note"))
        hotkeyNote.font = .systemFont(ofSize: 11)
        hotkeyNote.textColor = .tertiaryLabelColor

        let stack = NSStackView(views: [layoutRow, viewRow, termRow,
                                        NSBox.separatorLine(), hidden, folders,
                                        NSBox.separatorLine(), hotkeyRow, hotkeyNote,
                                        NSBox.separatorLine(), restoreSeeds,
                                        NSBox.separatorLine(), autoUpdate, autoDownload, checkUpdate,
                                        NSBox.separatorLine(), note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        return wrap(stack)
    }

    @objc private func defaultLayoutChanged(_ sender: NSPopUpButton) {
        Preferences.defaultLayoutRaw = sender.selectedTag()
    }

    @objc private func defaultViewChanged(_ sender: NSPopUpButton) {
        Preferences.defaultViewModeRaw = sender.selectedTag()
    }

    @objc private func terminalChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard Preferences.terminalOptions.indices.contains(idx) else { return }
        Preferences.terminalChoice = Preferences.terminalOptions[idx].id
    }

    @objc private func showHiddenChanged(_ sender: NSButton) {
        Preferences.showHiddenByDefault = sender.state == .on
    }

    @objc private func foldersFirstChanged(_ sender: NSButton) {
        Preferences.foldersFirst = sender.state == .on
    }

    @objc private func autoDownloadUpdatesChanged(_ sender: NSButton) {
        Preferences.autoDownloadUpdates = sender.state == .on
    }

    @objc private func autoCheckUpdatesChanged(_ sender: NSButton) {
        Preferences.autoCheckUpdates = sender.state == .on
    }

    @objc private func checkForUpdates() {
        UpdateController.shared.manualCheck(from: window)
    }

    @objc private func restoreDefaultSeeds() {
        let wcs = NSApp.windows.compactMap { $0.windowController as? MainWindowController }
        guard let first = wcs.first else { return }
        Task { @MainActor in
            let added = await first.sidebar.model.restoreDefaultSeeds()
            for wc in wcs.dropFirst() { wc.sidebar.model.rebuild() }
            Toast.show(String(format: L10n.t("toast.seedsRestored"), added), in: first.window)
        }
    }

    // MARK: 快捷键页（注册表驱动 + 录制）

    private func buildShortcutsTab() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)

        stack.addArrangedSubview(WorkspaceHotkeySettingsView())
        stack.addArrangedSubview(NSBox.separatorLine())

        let hint = NSTextField(wrappingLabelWithString: L10n.t("settings.shortcutHint"))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(hint)

        for entry in KeyBindings.registry {
            let label = NSTextField(labelWithString: L10n.t(entry.titleKey))
            label.font = .systemFont(ofSize: 12)
            label.widthAnchor.constraint(equalToConstant: 180).isActive = true
            let recorder = ShortcutRecorderButton(bindingID: entry.id)
            let reset = SettingsIconButton.shortcutReset(id: entry.id, command: label.stringValue,
                                                         target: self, action: #selector(resetBinding(_:)))
            let row = NSStackView(views: [label, recorder, reset])
            row.orientation = .horizontal
            row.spacing = 8
            stack.addArrangedSubview(row)
        }
        return wrap(stack)
    }

    @objc private func resetBinding(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        KeyBindings.reset(id)
        KeyBindings.rebuildMenus()
    }

    // MARK: 替代 Finder 页（原有内容）

    private let revealCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let revealStatus = NSTextField(wrappingLabelWithString: "")

    private func buildFinderTab() -> NSView {
        // I-28：Reveal 接管（NSFileViewer 全局键，QSpace 同机制）——「打开文件位置/在 Finder 中显示」
        // 族调用改落 NSpace 并选中目标；可随时关闭还给 Finder
        let revealHeader = NSTextField(labelWithString: L10n.t("settings.reveal.title"))
        revealHeader.font = .systemFont(ofSize: 13, weight: .semibold)
        revealCheck.title = L10n.t("settings.reveal.toggle")
        revealCheck.font = .systemFont(ofSize: 12)
        revealCheck.target = self
        revealCheck.action = #selector(revealToggled(_:))
        revealStatus.font = .systemFont(ofSize: 11)
        refreshRevealState()
        let revealNote = NSTextField(wrappingLabelWithString: L10n.t("settings.reveal.note"))
        revealNote.font = .systemFont(ofSize: 11)
        revealNote.textColor = .tertiaryLabelColor

        // I-25 UI 收尾：设默认程序被 OS 锁死后按钮=永败假按钮（违 FG-1），撤按钮改诚实状态陈述
        let folderHeader = NSTextField(labelWithString: L10n.t("settings.folderDefault.title"))
        folderHeader.font = .systemFont(ofSize: 13, weight: .semibold)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor

        let limitation = NSTextField(wrappingLabelWithString: L10n.t("settings.limitationNote"))
        limitation.font = .systemFont(ofSize: 11)
        limitation.textColor = .tertiaryLabelColor

        // 完全磁盘访问的按钮与说明统一收口在「权限」页（I-09 去重），此页只留替代 Finder 主题内容
        let stack = NSStackView(views: [revealHeader, revealCheck, revealStatus, revealNote,
                                        NSBox.separatorLine(),
                                        folderHeader, statusLabel, limitation])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        return wrap(stack)
    }

    /// 插件中的静态表单只有顶部约束，补齐文档高度。已有完整布局的编辑器保留自身滚动。
    private func scrollablePage(_ page: NSView) -> NSView {
        guard page.subviews.count == 1, let stack = page.subviews.first as? NSStackView,
              !page.constraints.contains(where: { $0.firstAttribute == .bottom || $0.secondAttribute == .bottom })
        else { return page }
        stack.bottomAnchor.constraint(equalTo: page.bottomAnchor).isActive = true
        return wrap(page)
    }

    /// 宽度跟随窗口以便长说明换行，高度由内容决定，结果展开时仍可滚到最后一项。
    private func wrap(_ document: NSView) -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
        ])
        return scroll
    }

    private func refreshFinderState() {
        if FinderIntegration.isDefaultFolderHandler {
            // 万一某个未来系统版本解锁——状态照实变绿
            statusLabel.stringValue = L10n.t("settings.isDefault")
            statusLabel.textColor = .systemGreen
        } else {
            statusLabel.stringValue = L10n.t("settings.folderDefault.locked")
            statusLabel.textColor = .secondaryLabelColor
        }
    }

    /// Reveal 接管状态刷新（三态：NSpace/Finder/其他——失效残留给红字警示+勾选即修复）
    private func refreshRevealState() {
        switch FinderIntegration.revealHandler {
        case .nspace:
            revealCheck.state = .on
            revealStatus.stringValue = L10n.t("settings.reveal.on")
            revealStatus.textColor = .systemGreen
        case .finder:
            revealCheck.state = .off
            revealStatus.stringValue = L10n.t("settings.reveal.off")
            revealStatus.textColor = .secondaryLabelColor
        case .other(let id, let resolvable):
            revealCheck.state = .off
            revealStatus.stringValue = String(format: L10n.t(resolvable ? "settings.reveal.other"
                                                                        : "settings.reveal.stale"), id)
            revealStatus.textColor = resolvable ? .secondaryLabelColor : .systemRed
        }
    }

    @objc private func revealToggled(_ sender: NSButton) {
        FinderIntegration.setRevealTakeover(sender.state == .on)
        refreshRevealState()
        Toast.show(L10n.t(sender.state == .on ? "toast.revealOn" : "toast.revealOff"), in: window)
    }

}

extension NSBox {
    static func separatorLine() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }
}

/// 与全局热键共用一个录制会话。Carbon 截取已注册的组合键时也会结束本次录制。
@MainActor
final class ShortcutRecorderButton: ShortcutRecordingButton {
    let bindingID: String

    init(bindingID: String) {
        self.bindingID = bindingID
        super.init(frame: .zero)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        NotificationCenter.default.addObserver(self, selector: #selector(bindingsChanged(_:)),
                                               name: KeyBindings.didChange, object: nil)
        refreshTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    override func refreshTitle() {
        title = KeyBindings.display(bindingID)
    }

    @objc private func bindingsChanged(_ note: Notification) {
        if !isRecording { refreshTitle() }
    }

    override func record(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection(GlobalHotkeyChord.supported)
        if event.keyCode == 51 && mods.isEmpty {
            KeyBindings.set(bindingID, key: "", mods: [])
        } else {
            guard let chars = event.charactersIgnoringModifiers, !chars.isEmpty else { cancel(); return }
            let key = event.keyCode == 51 ? "\u{8}" : chars.lowercased()
            let candidate = WorkspaceHotkey(mods: mods, code: UInt32(event.keyCode), key: key, display: key)
            let current = KeyBindings.binding(bindingID)
            if candidate.matches(key: current.key, mods: current.mods) { cancel(); return }
            guard !KeyBindings.conflictsWithWorkspaceHotkey(candidate),
                  !WorkspaceHotkeys.shared.contains(candidate.chord) else { conflict(); return }
            KeyBindings.set(bindingID, key: key, mods: mods)
        }
        cancel()
        KeyBindings.rebuildMenus()
    }
}

// MARK: - 设置项搜索键盘导航

extension SettingsWindowController: NSWindowDelegate {
    func windowDidResize(_ notification: Notification) {
        guard !hits.isEmpty, let tabs = tabsRef, let target = window?.firstResponder as? NSControl,
              target.isDescendant(of: tabs) else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        SettingsSearch.ensureVisible(target)
    }
}

extension SettingsWindowController: NSSearchFieldDelegate {
    // 编辑通知同步到达；搜索框稍后重复发来的 action 不能重置刚用方向键选中的行。
    func controlTextDidChange(_ notification: Notification) {
        searchChanged(searchField)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.insertTab(_:)):
            guard !hits.isEmpty else { return false }
            return window?.makeFirstResponder(resultsTable) == true
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard !hits.isEmpty else { return true }
            let row = selector == #selector(NSResponder.moveDown(_:)) ? 0 : hits.count - 1
            window?.makeFirstResponder(resultsTable)
            resultsTable.selectRowIndexes([row], byExtendingSelection: false)
            resultsTable.scrollRowToVisible(row)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            confirmResult()
        case #selector(NSResponder.cancelOperation(_:)):
            cancelSearch()
        default:
            return false
        }
        return true
    }
}

// MARK: - 设置项搜索结果表（数据源/委托）

extension SettingsWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { hits.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard hits.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("settingsHit")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView)
            ?? {
                let c = NSTableCellView()
                c.identifier = id
                let tf = NSTextField(labelWithString: "")
                tf.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
                tf.lineBreakMode = .byTruncatingMiddle
                tf.translatesAutoresizingMaskIntoConstraints = false
                c.addSubview(tf)
                c.textField = tf
                NSLayoutConstraint.activate([
                    tf.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 4),
                    tf.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                ])
                return c
            }()
        let h = hits[row]
        // 带上"在哪一页"——只给项名字的话，用户跳过去还得自己找是哪一页
        cell.textField?.stringValue = "\(h.text)  ·  \(h.tabLabel)"
        cell.toolTip = cell.textField?.stringValue
        return cell
    }
}
