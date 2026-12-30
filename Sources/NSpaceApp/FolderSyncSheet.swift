import AppKit
import FolderSyncEngine

extension MainWindowController {
    /// 菜单 menu.folderSync。仅捕获当前路径，不触发原有的 syncOtherPane 导航。
    @objc func showFolderSync(_ sender: Any?) {
        guard let window, window.attachedSheet == nil, let sheet = FolderSyncSheet(grid: grid) else { return }
        sheet.present(in: window)
    }
}

@MainActor
final class FolderSyncSheet: NSObject, NSWindowDelegate {
    /// 挂为 sheet 后系统关闭按钮被移除，NSPanel.performClose 不再询问 windowShouldClose。
    /// ⌘W 仍会向面板发送 performClose:，与 Esc 和底部按钮共用同一条处理路径。
    private final class Panel: NSPanel {
        override func performClose(_ sender: Any?) {
            (delegate as? FolderSyncSheet)?.cancelOrClose()
        }
    }

    private(set) var left: URL
    private(set) var right: URL?
    private var preview: FolderSyncPreview?
    private var review: FolderSyncSelection.Review?
    private(set) var work: Task<Void, Never>?
    private var feedback: FolderSyncFeedback?

    let panel: NSPanel = Panel(contentRect: NSRect(x: 0, y: 0, width: 920, height: 520),
                               styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private let leftButton = NSButton()
    private let rightButton = NSButton()
    private let leftPath = NSTextField(labelWithString: "")
    private let rightPath = NSTextField(labelWithString: "")
    private let compareButton = NSButton()
    private let table = FolderSyncTable(frame: .zero)
    private let empty = NSTextField(labelWithString: L10n.t("folderSync.identical"))
    private let edits = NSStackView()
    private let selectLeft = NSButton()
    private let selectRight = NSButton()
    private let clear = NSButton()
    private let showSame = NSButton(checkboxWithTitle: L10n.t("folderSync.showSame"), target: nil, action: nil)
    private let overwrite = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let detail = NSTextView.scrollableTextView()
    private let diagnostics = NSButton(checkboxWithTitle: L10n.t("folderSync.error.diagnostics"),
                                       target: nil, action: nil)
    private let hint = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let cancel = NSButton()
    private let proceed = NSButton()

    init?(grid: PaneGridController) {
        let panes = grid.visiblePanes
        guard panes.count == grid.layout.paneCount, panes.indices.contains(grid.activePaneIndex) else { return nil }
        // 仅在打开时配对一次。双列用网格内的实际横坐标，尚未分栏时按 makeSplit 的排列顺序。
        // 其余布局沿用活动窗格和下一可见窗格。选择目录后不再读取网格或根据焦点重排。
        let first: Int
        if grid.layout == .dualH {
            grid.view.layoutSubtreeIfNeeded()
            let x = panes.map { $0.view.convert($0.view.bounds, to: grid.view).midX }
            first = x[1] < x[0] ? 1 : 0
        } else {
            first = grid.activePaneIndex
        }
        left = panes[first].activeTab.browser.current
        right = panes.count > 1 ? panes[(first + 1) % panes.count].activeTab.browser.current : nil
        super.init()
        build()
        reset()
    }

    func present(in window: NSWindow) {
        // 生命周期按宿主窗口隔离，结束 sheet 后释放，允许不同窗口各自比较。
        window.beginSheet(panel) { [self] _ in work?.cancel() }
    }

    private func build() {
        panel.title = L10n.t("folderSync.title")
        panel.contentMinSize = NSSize(width: 720, height: 360)
        panel.delegate = self
        panel.hidesOnDeactivate = false
        guard let root = panel.contentView else { return }
        func configure(_ button: NSButton, _ key: String, _ action: Selector) {
            button.bezelStyle = .rounded
            button.title = L10n.t(key)
            button.target = self
            button.action = action
        }
        func folder(_ button: NSButton, _ field: NSTextField, _ key: String) -> NSStackView {
            configure(button, key, #selector(chooseFolder(_:)))
            button.image = .officialSymbol("folder", accessibility: L10n.t("folderSync.choose"))
            button.imagePosition = .imageLeading
            button.toolTip = L10n.t("folderSync.choose")
            field.isSelectable = true
            field.font = .systemFont(ofSize: 12)
            field.lineBreakMode = .byTruncatingMiddle
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            return NSStackView(views: [button, field])
        }
        let lhs = folder(leftButton, leftPath, "folderSync.left")
        let rhs = folder(rightButton, rightPath, "folderSync.right")
        configure(compareButton, "folderSync.compare", #selector(compare))
        let folders = NSStackView(views: [lhs, rhs, compareButton])
        lhs.widthAnchor.constraint(equalTo: rhs.widthAnchor).isActive = true

        configure(selectLeft, "folderSync.selectLeft", #selector(selectMissing(_:)))
        configure(selectRight, "folderSync.selectRight", #selector(selectMissing(_:)))
        configure(clear, "folderSync.clear", #selector(selectMissing(_:)))
        showSame.target = self
        showSame.action = #selector(displayPreview)
        for button in [selectLeft, selectRight, clear, showSame] {
            button.controlSize = .small
            edits.addArrangedSubview(button)
        }
        edits.isHidden = true
        overwrite.target = self
        overwrite.action = #selector(updateControls)
        diagnostics.target = self
        diagnostics.action = #selector(displayResult)
        progress.style = .bar
        progress.controlSize = .small
        if let text = detail.documentView as? NSTextView {
            text.isEditable = false
            text.isSelectable = true
            text.textContainerInset = NSSize(width: 12, height: 12)
            text.font = .systemFont(ofSize: 12)
            text.textColor = .labelColor
        }
        table.onSelectionChange = { [weak self] in self?.updateControls() }
        empty.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        for label in [hint, status] {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        configure(cancel, "folderSync.close", #selector(cancelOrClose))
        cancel.keyEquivalent = "\u{1b}"
        configure(proceed, "folderSync.review", #selector(advance))
        let footer = NSStackView(views: [status, cancel, proceed])
        for row in [folders, lhs, rhs, edits, footer] {
            row.orientation = .horizontal
            row.spacing = 8
            row.alignment = .centerY
        }
        for view in [folders, hint, table, empty, detail, edits, overwrite, diagnostics, progress, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        for view in [folders, hint, table, detail, progress, footer] as [NSView] {
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20)
            ])
        }
        NSLayoutConstraint.activate([
            folders.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            hint.topAnchor.constraint(equalTo: folders.bottomAnchor, constant: 8),
            table.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 12),
            table.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -44),
            empty.centerXAnchor.constraint(equalTo: table.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: table.centerYAnchor),
            detail.topAnchor.constraint(equalTo: table.topAnchor),
            detail.bottomAnchor.constraint(equalTo: table.bottomAnchor),
            edits.leadingAnchor.constraint(equalTo: table.leadingAnchor),
            edits.centerYAnchor.constraint(equalTo: table.bottomAnchor, constant: 20),
            overwrite.leadingAnchor.constraint(equalTo: edits.leadingAnchor),
            overwrite.centerYAnchor.constraint(equalTo: edits.centerYAnchor),
            diagnostics.leadingAnchor.constraint(equalTo: edits.leadingAnchor),
            diagnostics.centerYAnchor.constraint(equalTo: edits.centerYAnchor),
            progress.centerYAnchor.constraint(equalTo: edits.centerYAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ])
    }

    @objc private func chooseFolder(_ sender: NSButton) {
        guard work == nil, review == nil, panel.attachedSheet == nil else { return }
        let choosingLeft = sender === leftButton
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = false
        picker.allowsMultipleSelection = false
        picker.directoryURL = choosingLeft ? left : right ?? left
        picker.message = L10n.t(choosingLeft ? "folderSync.left" : "folderSync.right")
        picker.beginSheetModal(for: panel) { [weak self] result in
            guard let self, result == .OK, let url = picker.url else { return }
            self.applyChosenDirectory(url, onLeft: choosingLeft)
        }
    }

    func applyChosenDirectory(_ url: URL, onLeft: Bool) {
        guard work == nil, review == nil else { return }
        if onLeft { left = url } else { right = url }
        reset()
    }

    private func reset() {
        preview = nil
        review = nil
        feedback = nil
        diagnostics.isHidden = true
        diagnostics.state = .off
        overwrite.state = .off
        table.selection = FolderSyncSelection()
        table.display([], editable: false)
        table.isHidden = false
        empty.isHidden = true
        detail.isHidden = true
        (detail.documentView as? NSTextView)?.string = ""
        leftPath.stringValue = left.path
        rightPath.stringValue = right?.path ?? L10n.t("folderSync.choose")
        leftPath.toolTip = left.path
        rightPath.toolTip = right?.path
        status.textColor = .secondaryLabelColor
        status.stringValue = right == nil ? L10n.t("folderSync.choose") : L10n.t("folderSync.ready")
        updateControls()
    }

    @objc private func updateControls() {
        let busy = work != nil
        let editing = preview != nil && review == nil && !busy
        let replacements = review?.replacements ?? 0
        let direction = review?.singleDirection
        leftButton.title = L10n.t("folderSync.left")
        rightButton.title = L10n.t("folderSync.right")
        if let direction {
            let toRight = direction == .leftToRight
            leftButton.title += " · " + L10n.t(toRight ? "conflict.source" : "conflict.existing")
            rightButton.title += " · " + L10n.t(toRight ? "conflict.existing" : "conflict.source")
        }
        leftButton.isEnabled = !busy && review == nil
        rightButton.isEnabled = leftButton.isEnabled
        compareButton.isEnabled = leftButton.isEnabled && right != nil
        edits.isHidden = !editing
        clear.isEnabled = table.selection.count > 0
        overwrite.isHidden = busy || replacements == 0
        overwrite.title = L10n.f("folderSync.allowReplace", replacements)
        progress.isHidden = !busy
        cancel.title = L10n.t(busy ? "common.cancel" : review != nil ? "menu.back" : "folderSync.close")
        cancel.isEnabled = work?.isCancelled != true
        proceed.isHidden = busy || preview == nil
        proceed.title = L10n.t(review == nil ? "folderSync.review" : "folderSync.start")
        proceed.isEnabled = !busy && (review?.canExecute(allowReplacement: overwrite.state == .on)
                                      ?? table.selection.canReview)
        hint.stringValue = L10n.t(review == nil ? "folderSync.hint" : "folderSync.reviewHint")
        hint.toolTip = hint.stringValue
        if editing, let preview {
            let pending = table.selection.pending.count
            status.textColor = pending == 0 ? .secondaryLabelColor : .systemOrange
            status.stringValue = pending > 0 ? L10n.f("folderSync.pending", pending)
                : L10n.f("status.itemsSelected", preview.entries.count, table.selection.count)
        }
        status.toolTip = status.stringValue
    }

    @objc private func displayPreview() {
        guard let preview, review == nil else { return }
        let rows = showSame.state == .on ? preview.entries : preview.entries.filter { $0.difference != .identical }
        table.display(rows, editable: true)
        empty.isHidden = !rows.isEmpty
        updateControls()
    }

    @objc private func selectMissing(_ sender: NSButton) {
        guard let preview, review == nil, work == nil else { return }
        if sender === clear {
            table.selection = FolderSyncSelection()
        } else {
            let difference: FolderSyncDifference = sender === selectLeft ? .leftOnly : .rightOnly
            for entry in preview.entries where entry.difference == difference {
                table.selection.check(entry, true)
            }
        }
        displayPreview()
    }

    @objc private func advance() {
        guard work == nil, let preview else { return }
        if let review {
            let allow = review.replacements > 0 && overwrite.state == .on
            guard review.canExecute(allowReplacement: allow) else { return }
            start(review: review, replace: allow)
        } else if let snapshot = table.selection.review(in: preview) {
            review = snapshot
            overwrite.state = .off
            table.display(snapshot.rows, editable: false, review: snapshot)
            let toRight = snapshot.toRight
            status.textColor = .labelColor
            status.stringValue = L10n.f("folderSync.summary", toRight, snapshot.rows.count - toRight,
                                        snapshot.replacements)
            updateControls()
        }
    }

    @objc private func cancelOrClose() {
        guard panel.attachedSheet == nil, cancel.isEnabled else { return }
        if let work {
            work.cancel()
            status.stringValue = L10n.t("folderSync.cancelling")
            updateControls()
        } else if review != nil {
            review = nil
            overwrite.state = .off
            displayPreview()
        } else {
            panel.sheetParent?.endSheet(panel)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancelOrClose()
        return false
    }

    @objc private func compare() {
        guard work == nil, review == nil, right != nil else { return }
        reset()
        start(review: nil, replace: false)
    }

    // 废纸篓判断需要读取挂载卷信息，慢盘不能阻塞 AppKit。
    @concurrent private static func containsTrashLocation(_ left: URL, _ right: URL) async -> Bool {
        TrashLocation.isInsideTrash(left) || TrashLocation.isInsideTrash(right)
    }

    private func start(review: FolderSyncSelection.Review?, replace: Bool) {
        guard let right else { return }
        status.textColor = .secondaryLabelColor
        status.stringValue = L10n.t("progress.preparing")
        progress.isIndeterminate = true
        progress.startAnimation(nil)
        work = Task { [left] in
            // 后台分块回调只保留最新值，避免每个文件都向主线程排一个任务。
            let (stream, sink) = AsyncStream.makeStream(of: FolderSyncProgress.self,
                                                        bufferingPolicy: .bufferingNewest(1))
            let updates = Task {
                for await event in stream {
                    guard !Task.isCancelled, work?.isCancelled == false else { return }
                    showProgress(event)
                    try? await Task.sleep(for: .milliseconds(80))
                }
            }
            defer {
                sink.finish()
                updates.cancel()
                work = nil
                progress.stopAnimation(nil)
                updateControls()
            }
            do {
                try Task.checkCancellation()
                if let review {
                    let receipt = try await FolderSyncNode.execute(
                        review.preview, selections: review.directions, confirmed: true, replaceExisting: replace
                    ) { sink.yield($0) }
                    let copied = Formatters.size.string(fromByteCount: receipt.bytesCopied)
                    showResult(.result(receipt, copied: copied, review: review),
                               isError: receipt.selectedFailureCount > 0 || !receipt.skipped.isEmpty,
                               isWarning: receipt.directoryWarningCount > 0)
                } else {
                    let inTrash = await Self.containsTrashLocation(left, right)
                    try Task.checkCancellation()
                    guard !inTrash else {
                        showResult(.init(summary: L10n.t("folderSync.trash")), isError: true)
                        return
                    }
                    let result = try await FolderSyncNode.compare(left: left, right: right) { sink.yield($0) }
                    try Task.checkCancellation()
                    preview = result
                    selectLeft.isEnabled = result.entries.contains { $0.difference == .leftOnly }
                    selectRight.isEnabled = result.entries.contains { $0.difference == .rightOnly }
                    showSame.isEnabled = result.entries.contains { $0.difference == .identical }
                    displayPreview()
                }
            } catch is CancellationError {
                showResult(.init(summary: L10n.t("progress.cancelled")), isError: false)
            } catch {
                showResult(.failure(error, comparing: review == nil), isError: true)
            }
        }
        updateControls()
    }

    private func showProgress(_ event: FolderSyncProgress) {
        if event.total > 0 {
            progress.isIndeterminate = false
            progress.maxValue = Double(event.bytesTotal > 0 ? event.bytesTotal : Int64(event.total))
            progress.doubleValue = Double(event.bytesTotal > 0 ? event.bytesCompleted : Int64(event.completed))
        }
        let bytes = Formatters.size.string(fromByteCount: event.bytesCompleted)
        if event.verifyingReplacement {
            status.stringValue = SyncText.get("sync.verifying", event.completed, event.total, event.relativePath)
        } else {
            status.stringValue = event.total == 0
                ? L10n.f("folderSync.comparing", event.completed, bytes, event.relativePath)
                : L10n.f("folderSync.executing", event.completed, event.total, bytes, event.relativePath)
        }
        status.toolTip = status.stringValue
    }

    /// 成功、取消和失败都丢弃旧快照。必须重新比较才能再次提交。
    private func showResult(_ result: FolderSyncFeedback, isError: Bool, isWarning: Bool = false) {
        reset()
        feedback = result
        status.textColor = isError ? .systemRed : isWarning ? .systemOrange : .labelColor
        status.stringValue = result.summary
        table.isHidden = true
        detail.isHidden = false
        diagnostics.isHidden = result.diagnostics.isEmpty
        displayResult()
    }

    @objc private func displayResult() {
        guard let feedback, let text = detail.documentView as? NSTextView else { return }
        let expanded = diagnostics.state == .on
        text.string = feedback.text(showDiagnostics: expanded)
        // 诊断附在长清单末尾，展开时直接滚到首条，收起后回到摘要。
        let start = expanded ? text.string.utf16.count - feedback.diagnostics.utf16.count : 0
        text.scrollRangeToVisible(NSRange(location: start, length: 0))
    }
}
