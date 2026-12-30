import AppKit
import ArchiveEngine
import NSpaceContracts
import UniformTypeIdentifiers

/// 显式命令打开的归档浏览器。每个窗口独立持有自己的 sheet，不接管文件打开动作。
@MainActor
final class ArchiveBrowserController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private struct MenuContext {
        let source: ArchiveSource
        weak var window: NSWindow?
        weak var pane: PaneViewController?
    }

    static func canBrowse(_ selection: [FileItem]) -> Bool {
        guard selection.count == 1, let item = selection.first else { return false }
        return ArchiveEngineNode.canBrowse(item.url) && ArchiveSource(item: item) != nil
    }

    enum Operation {
        case browse
        case extract(encrypted: Bool)

        func feedback(for error: any Error) -> (message: String, cancelled: Bool) {
            if error is CancellationError { return (L10n.t("progress.cancelled"), true) }
            let issue = error as? ArchiveError
            // 仅识别引擎固定的无路径限额错误，不向用户回显工具 stderr。
            if let issue, issue.path == nil {
                switch issue.localizedDescription {
                case "压缩包目录过大，无法安全浏览":
                    return (L10n.t("archive.browser.limit.index"), false)
                case "解压内容超过本次允许的大小":
                    return (L10n.t("archive.browser.limit.bytes"), false)
                default: break
                }
            }
            let key: String
            switch (issue?.errorClass, self) {
            case (.transient, _): key = "archive.browser.error.retry"
            case (.logic, .extract): key = "archive.browser.error.selection"
            case (_, .extract(true)) where issue?.path != nil: key = "archive.browser.error.password"
            case (_, _) where issue?.path != nil: key = "archive.browser.error.source"
            case (_, .browse): key = "archive.browser.error.format"
            case (_, .extract): key = "archive.browser.error.output"
            }
            let advice = L10n.t(key)
            let format: String = switch self {
            case .browse: "archive.browser.readError"
            case .extract: "archive.browser.extractError"
            }
            // 旧资源若尚无建议文案，仍保留本地化的失败说明，避免显示键名。
            let message = L10n.f(format, advice == key ? "" : advice)
            return (message.trimmingCharacters(in: .whitespacesAndNewlines), false)
        }
    }

    /// 三视图的 FileContextMenuBuilder 可直接传 selection 和 target。须在整包解压的 guard 之前调用。
    static func menuItem(selection: [FileItem], target: AnyObject) -> NSMenuItem? {
        guard selection.count == 1, let file = selection.first, ArchiveEngineNode.canBrowse(file.url),
              let source = ArchiveSource(item: file),
              let owner = target as? NSViewController, let window = owner.viewIfLoaded?.window,
              window.attachedSheet == nil else { return nil }
        let title = L10n.t("menu.browseArchive")
        let item = NSMenuItem(title: title, action: #selector(openArchive(_:)), keyEquivalent: "")
        item.image = NSImage.officialSymbol("doc.zipper", fallback: "archivebox", accessibility: title)
        item.target = self
        item.representedObject = MenuContext(source: source, window: window, pane: owner.parent as? PaneViewController)
        return item
    }

    @objc private static func openArchive(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? MenuContext else { return }
        present(source: context.source, in: context.window, sourcePane: context.pane)
    }

    static func present(selection: [FileItem], in window: NSWindow?, sourcePane: PaneViewController? = nil) {
        guard selection.count == 1, let file = selection.first, let source = ArchiveSource(item: file) else { return }
        present(source: source, in: window, sourcePane: sourcePane)
    }

    static func present(source: ArchiveSource, in window: NSWindow?, sourcePane: PaneViewController? = nil) {
        guard let window, window.attachedSheet == nil, ArchiveEngineNode.canBrowse(source.url) else { return }
        guard source.isCurrent else {
            Toast.show(L10n.t("archive.sourceChanged"), in: window)
            return
        }
        let controller = ArchiveBrowserController(archive: source.url)
        let panel = NSPanel(contentRect: controller.view.frame, styleMask: [.titled, .resizable],
                            backing: .buffered, defer: false)
        panel.title = source.url.lastPathComponent
        panel.contentMinSize = NSSize(width: 520, height: 280)
        panel.contentViewController = controller
        panel.initialFirstResponder = controller.table
        // 右击只更新活动窗格。让 AppKit 在挂 sheet 前记住正确的响应者，
        // 关闭、Esc、⌘W 共用系统恢复流程，避免结束动画后抢走新焦点。
        let pane = sourcePane ?? (window.windowController as? MainWindowController)?.grid.activePane
        let canFocusFiles = (window.firstResponder as? NSText).map(FileIconItem.isReadOnlyNameEditor) ?? true
        if let pane, pane.isPaneActiveProvider?() == true, pane.viewIfLoaded?.window === window,
           canFocusFiles, window.firstResponder !== pane.focusTarget {
            pane.focusFileView()
        }
        window.beginSheet(panel) { _ in controller.work?.cancel() }
        controller.refresh(nil)
    }

    private let archive: URL
    private let shortcut: @MainActor (String) -> (key: String, mods: NSEvent.ModifierFlags)
    private var navigation: ArchiveBrowserNavigation?
    private(set) var work: Task<Void, Never>?
    let table = NSTableView()
    private let back = NSButton()
    private let forward = NSButton()
    private let up = NSButton()
    private let reload = NSButton()
    private let pathLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let closeButton = NSButton()
    private let extractButton = NSButton()

    init(archive: URL, shortcut: @escaping @MainActor (String) -> (key: String, mods: NSEvent.ModifierFlags) = KeyBindings.binding) {
        self.archive = archive
        self.shortcut = shortcut
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 440))
        configure(back, "chevron.backward", "arrow.left", binding: "back", action: #selector(goBack(_:)))
        configure(forward, "chevron.forward", "arrow.right", binding: "forward", action: #selector(goForward(_:)))
        configure(up, "arrow.up", "chevron.up", binding: "goUp", action: #selector(goUpFolder(_:)))
        configure(reload, "arrow.clockwise", "arrow.triangle.2.circlepath", binding: "refresh", action: #selector(refresh(_:)))
        pathLabel.font = .systemFont(ofSize: 13)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [back, forward, up, pathLabel, reload])
        header.distribution = .fill
        header.spacing = 4
        header.setCustomSpacing(12, after: up)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        table.style = .fullWidth
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (key, width) in [("name", 400), ("kind", 144), ("size", 112)] {
            let column = NSTableColumn(identifier: .init(key))
            column.title = L10n.t("column." + key)
            column.width = CGFloat(width)
            column.minWidth = 80
            column.resizingMask = key == "name" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            if key == "size" { column.headerCell.alignment = .right }
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(activateRow)
        emptyLabel.alignment = .center
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.maximumNumberOfLines = 4
        emptyLabel.lineBreakMode = .byTruncatingTail

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        status.lineBreakMode = .byTruncatingMiddle
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        closeButton.bezelStyle = .rounded
        closeButton.target = self
        closeButton.action = #selector(closeOrCancel)
        closeButton.keyEquivalent = "\u{1b}"
        extractButton.bezelStyle = .rounded
        extractButton.title = L10n.t("archive.browser.extract")
        extractButton.target = self
        extractButton.action = #selector(chooseDestination)
        extractButton.keyEquivalent = "\r"
        let footer = NSStackView(views: [spinner, status, closeButton, extractButton])
        footer.distribution = .fill
        footer.spacing = 8

        let separator = NSBox()
        separator.boxType = .separator
        for content in [header, scroll, emptyLabel, separator, footer] as [NSView] {
            content.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(content)
        }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -24),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            separator.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footer.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 12),
            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
        ])
    }

    private func configure(_ button: NSButton, _ symbol: String, _ fallback: String, binding: String, action: Selector) {
        let title = L10n.t("menu." + binding)
        button.image = NSImage.officialSymbol(symbol, fallback: fallback, accessibility: title)
        button.imagePosition = .imageOnly
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.target = self
        button.action = action
        let shortcut = self.shortcut(binding)
        button.keyEquivalent = shortcut.key
        button.keyEquivalentModifierMask = shortcut.mods
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    // MARK: - 浏览和目录往返

    @objc private func refresh(_ sender: Any?) {
        guard work == nil, view.window?.attachedSheet == nil else { return }
        navigation = nil
        showRows(selection: [])
        work = Task { [weak self, archive] in
            do {
                let listing = try await ArchiveEngineNode().browse(archive)
                try Task.checkCancellation()
                guard let self else { return }
                self.work = nil
                self.navigation = ArchiveBrowserNavigation(listing)
                self.showRows(selection: [])
            } catch {
                self?.finish(.browse, error: error)
            }
        }
        updateControls()
        showStatus(L10n.t("archive.browser.loading"))
    }

    @objc private func goBack(_ sender: Any?) { move(.back) }
    @objc private func goForward(_ sender: Any?) { move(.forward) }
    @objc private func goUpFolder(_ sender: Any?) { move(.up) }
    @objc private func goDownFolder(_ sender: Any?) {
        guard table.numberOfSelectedRows == 1 else { return }
        move(.enter(table.selectedRow))
    }
    @objc private func openSelected(_ sender: Any?) { goDownFolder(sender) }

    @objc private func activateRow() {
        let index = table.clickedRow
        guard let rows = navigation?.rows, rows.indices.contains(index) else { return }
        if rows[index].isDirectory {
            move(.enter(index))
        } else if table.selectedRowIndexes.contains(index) {
            chooseDestination()
        }
    }

    private func move(_ step: ArchiveBrowserNavigation.Step) {
        guard work == nil, view.window?.attachedSheet == nil,
              let selection = navigation?.move(step, selection: table.selectedRowIndexes) else { return }
        showRows(selection: selection)
    }

    private func showRows(selection: IndexSet) {
        let path = navigation?.path ?? ""
        pathLabel.stringValue = path.isEmpty ? archive.lastPathComponent : archive.lastPathComponent + "/" + path
        pathLabel.toolTip = pathLabel.stringValue
        table.reloadData()
        table.selectRowIndexes(selection, byExtendingSelection: false)
        if let index = selection.first { table.scrollRowToVisible(index) }
        else if table.numberOfRows > 0 { table.scrollRowToVisible(0) }
        emptyLabel.isHidden = navigation?.rows.isEmpty != true
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.toolTip = nil
        emptyLabel.stringValue = path.isEmpty ? L10n.t("archive.browser.empty") : L10n.t("empty.folder")
        updateControls()
        showCounts()
        view.window?.makeFirstResponder(table)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { navigation?.rows.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, let rows = navigation?.rows, rows.indices.contains(row) else { return nil }
        let entry = rows[row]
        let reused = tableView.makeView(withIdentifier: id, owner: self)
        if id.rawValue == "name" {
            let cell = reused as? NameCellView ?? NameCellView(identifier: id)
            let symbol = entry.isDirectory ? "folder" : entry.isEncrypted ? "lock.doc" : "doc"
            let icon = NSImage.officialSymbol(symbol, fallback: "doc", accessibility: entry.name)
            cell.configure(icon: icon ?? NSWorkspace.shared.icon(for: .data), name: entry.name, dimmed: false)
            cell.toolTip = entry.path
            return cell
        }
        let cell = reused as? TextCellView ?? TextCellView(identifier: id)
        if id.rawValue == "size" {
            if let size = entry.size {
                let parts = Formatters.sizeParts(fromByteCount: size)
                cell.configureSize(value: parts.value, unit: parts.unit, alignment: .right)
            } else {
                cell.configure("", alignment: .right)
            }
        } else {
            let ext = (entry.name as NSString).pathExtension
            let type = entry.isDirectory ? nil : UTType(filenameExtension: ext)?.identifier
            let kind = entry.isEncrypted ? L10n.t("archive.browser.encrypted")
                : Formatters.kind(forTypeID: type, isDirectory: entry.isDirectory)
            cell.configure(kind, alignment: .left)
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard work == nil else { return }
        updateControls()
        showCounts()
    }

    // MARK: - 先冻结选区，再由系统目录面板确认目标；不复用整包解压或其删除原包偏好。

    @objc private func chooseDestination() {
        guard work == nil, let window = view.window, window.attachedSheet == nil, let navigation else { return }
        let paths = navigation.selectedPaths(table.selectedRowIndexes)
        guard !paths.isEmpty else { return }
        let listing = navigation.listing
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = false
        picker.allowsMultipleSelection = false
        picker.directoryURL = archive.deletingLastPathComponent()
        picker.prompt = L10n.t("menu.extractTo.prompt")
        picker.message = L10n.f("archive.browser.confirm", paths.count)

        let password = NSSecureTextField()
        let encrypted = navigation.requiresPassword(for: table.selectedRowIndexes)
        if encrypted {
            let label = L10n.t("archive.browser.password")
            password.setAccessibilityLabel(label)
            password.widthAnchor.constraint(equalToConstant: 200).isActive = true
            let accessory = NSStackView(views: [NSTextField(labelWithString: label), password])
            accessory.spacing = 8
            accessory.frame.size = accessory.fittingSize
            picker.accessoryView = accessory
            picker.isAccessoryViewDisclosed = true
        }
        picker.beginSheetModal(for: window) { [weak self, weak picker] response in
            defer { password.stringValue = "" }
            guard let self, self.view.window?.sheetParent != nil else { return }
            guard response == .OK, let directory = picker?.url else {
                self.showCounts()
                self.view.window?.makeFirstResponder(self.table)
                return
            }
            guard directory.isFileURL, directory.host?.isEmpty != false, !TrashLocation.isInsideTrash(directory) else {
                self.showStatus(L10n.t("archive.browser.destinationError"), error: true)
                return
            }
            self.extractSelection(paths, from: listing, to: directory, password: encrypted ? password.stringValue : nil)
        }
    }

    func extractSelection(_ paths: [String], from listing: ArchiveListing, to directory: URL, password: String?) {
        guard work == nil else { return }
        work = Task { [weak self] in
            do {
                let result = try await ArchiveEngineNode().extractSelected(paths, from: listing, to: directory,
                                                                          password: password)
                // 若提交后才收到取消，以引擎实际返回的新建目录为准。
                guard let self else { return }
                self.finishWork()
                self.showStatus(L10n.f("archive.browser.extracted", result.path))
            } catch {
                self?.finish(.extract(encrypted: password != nil), error: error)
            }
        }
        updateControls()
        showStatus(L10n.t("archive.browser.extracting"))
    }

    @objc private func closeOrCancel() {
        if let work {
            work.cancel()
            closeButton.isEnabled = false
            showStatus(L10n.t("archive.browser.cancelling"))
        } else if let panel = view.window {
            panel.sheetParent?.endSheet(panel)
        }
    }

    private func finishWork() {
        work = nil
        updateControls()
        // NSTableView 被禁用会交还第一响应者。只接回窗口本身持有的焦点。
        if let window = view.window, window.attachedSheet == nil, window.firstResponder === window {
            window.makeFirstResponder(table)
        }
    }

    private func finish(_ operation: Operation, error: any Error) {
        finishWork()
        let (message, cancelled) = operation.feedback(for: error)
        switch operation {
        case .browse:
            emptyLabel.stringValue = message
            emptyLabel.toolTip = message
            emptyLabel.textColor = cancelled ? .secondaryLabelColor : .systemRed
            emptyLabel.isHidden = false
            showStatus("")
        case .extract:
            showStatus(message, error: !cancelled)
        }
    }

    private func updateControls() {
        let idle = work == nil
        back.isEnabled = idle && navigation?.canGoBack == true
        forward.isEnabled = idle && navigation?.canGoForward == true
        up.isEnabled = idle && navigation?.canGoUp == true
        reload.isEnabled = idle
        table.isEnabled = idle
        extractButton.isEnabled = idle && navigation != nil && table.numberOfSelectedRows > 0
        closeButton.title = idle ? L10n.t("menu.closeWindow") : L10n.t("common.cancel")
        closeButton.isEnabled = true
        if idle { spinner.stopAnimation(nil) } else { spinner.startAnimation(nil) }
    }

    private func showCounts() {
        let count = table.numberOfSelectedRows
        showStatus(count > 0 ? L10n.f("status.itemsSelected", table.numberOfRows, count)
                             : L10n.f("status.items", table.numberOfRows))
    }

    private func showStatus(_ message: String, error: Bool = false) {
        status.textColor = error ? .systemRed : .secondaryLabelColor
        status.maximumNumberOfLines = error ? 3 : 1
        status.lineBreakMode = error ? .byWordWrapping : .byTruncatingMiddle
        status.stringValue = message
        status.toolTip = message
    }
}

// 沿用主菜单已有的响应链和快捷键。包内只有文件夹可“打开”，文件只可显式解压。
extension ArchiveBrowserController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard work == nil, view.window?.attachedSheet == nil else { return false }
        switch menuItem.action {
        case #selector(goBack(_:)): return back.isEnabled
        case #selector(goForward(_:)): return forward.isEnabled
        case #selector(goUpFolder(_:)): return up.isEnabled
        case #selector(goDownFolder(_:)), #selector(openSelected(_:)):
            let row = table.selectedRow
            guard table.numberOfSelectedRows == 1, let rows = navigation?.rows,
                  rows.indices.contains(row) else { return false }
            return rows[row].isDirectory
        default: return true
        }
    }
}
