import AppKit
import NSpaceKernel
import NSpaceContracts

@MainActor
private final class ProgressStack: NSStackView {
    override var isFlipped: Bool { true }
}

/// 短任务不闪窗。失败立即显示，每条结果独立关闭，后续任务不延长也不截短它的阅读时间。
@MainActor
final class ProgressWindowController: NSWindowController, NSWindowDelegate {
    static let shared = ProgressWindowController()

    private var kernel: OperationKernel?
    private var streamTask: Task<Void, Never>?
    private var active: [UUID: ProgressRowView] = [:]
    private var rates: [UUID: (bytes: Int64, at: Date)] = [:]
    private let stack = ProgressStack()
    private let emptyLabel = NSTextField(labelWithString: L10n.t("progress.empty"))
    private var pendingShow: Task<Void, Never>?
    private var finished: [(id: UUID, view: NSView, expiry: Task<Void, Never>)] = []
    private var recentTerminalIDs: [UUID] = []
    private let failureLifetime: Duration
    private let showPanel: (NSWindow) -> Void

    init(failureLifetime: Duration = .seconds(30),
         showPanel: @escaping (NSWindow) -> Void = { $0.center(); $0.orderFront(nil) }) {
        self.failureLifetime = failureLifetime
        self.showPanel = showPanel
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 490, height: 96),
                            styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = L10n.t("progress.title")
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = stack
        panel.contentView = scroll
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    deinit {
        streamTask?.cancel()
        pendingShow?.cancel()
        finished.forEach { $0.expiry.cancel() }
    }

    @objc func toggleVisible(_ sender: Any?) {
        if window?.isVisible == true {
            window?.close()
        } else {
            window?.center()
            window?.makeKeyAndOrderFront(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        // 关闭任务窗只确认已结束的记录。活动任务继续，后续进度不会把窗强行打开。
        cancelPendingShow()
        for item in finished {
            item.expiry.cancel()
            item.view.removeFromSuperview()
        }
        finished.removeAll()
        layoutRows()
    }

    func start(kernel: OperationKernel) {
        guard streamTask == nil else { return }
        self.kernel = kernel
        streamTask = Task { [weak self] in
            for await p in await kernel.projections() {
                guard !Task.isCancelled else { break }
                let receipt = p.state.isTerminal ? await kernel.receipt(p.id) : nil
                self?.apply(p, receipt: receipt)
            }
        }
    }

    func apply(_ p: OperationProjection, receipt: OperationReceipt? = nil) {
        let id = p.id
        guard !recentTerminalIDs.contains(id) else { return }
        if !p.state.isTerminal {
            if let row = active[id] {
                row.update(p, rate: rate(for: p), receipt: nil)
                return
            }
            let row = ProgressRowView(kind: p.kind)
            row.onCancel = { [weak self] in Task { await self?.kernel?.cancel(id) } }
            active[id] = row
            row.update(p, rate: rate(for: p), receipt: nil)
            insert(row)
            scheduleShow()
            return
        }

        // 内核终态不再改变。已读记录即使重放也不应再次弹窗，去重范围与内核默认历史一致。
        recentTerminalIDs.append(id)
        if recentTerminalIDs.count > 200 { recentTerminalIDs.removeFirst() }
        rates[id] = nil
        let existing = active.removeValue(forKey: id)
        if active.isEmpty { cancelPendingShow() }

        if case let .failed(message, errorClass) = p.state {
            existing?.removeFromSuperview()
            // 整包解压、行内改名及删除的部分失败已有各自的 sheet、原位提示或汇总。
            guard p.kind != .extract, p.kind != .rename,
                  !((p.kind == .trash || p.kind == .delete) && receipt != nil) else {
                layoutRows()
                return
            }
            cancelPendingShow()
            let failure = ProgressFailureView(projection: p, receipt: receipt, message: message,
                                              errorClass: errorClass)
            failure.onDismiss = { [weak self] in self?.dismiss(id) }
            failure.onResize = { [weak self] in self?.layoutRows() }
            retainResult(failure, id: id)
            insert(failure, first: true)
            stack.scroll(.zero)
            if let window, !window.isVisible { showPanel(window) }
        } else {
            let row = existing ?? ProgressRowView(kind: p.kind)
            row.update(p, rate: nil, receipt: receipt)
            retainResult(row, id: id)
            if existing == nil { insert(row) }
        }
    }

    private func insert(_ view: NSView, first: Bool = false) {
        stack.insertArrangedSubview(view, at: first ? 0 : stack.arrangedSubviews.count)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        layoutRows()
    }

    private func layoutRows() {
        guard let window else { return }
        emptyLabel.isHidden = !stack.arrangedSubviews.isEmpty
        window.layoutIfNeeded()
        let height = min(360, max(96, ceil(stack.fittingSize.height)))
        var frame = window.frame
        let change = height - window.contentLayoutRect.height
        if change != 0 {
            frame.origin.y -= change
            frame.size.height += change
            window.setFrame(frame, display: true)
        }
        if !emptyLabel.isHidden { window.orderOut(nil) }
    }

    /// 完成项和失败项分别限量，避免短时间的大批成功任务把尚未读过的失败挤掉。
    private func retainResult(_ view: NSView, id: UUID) {
        let failure = view is ProgressFailureView
        let lifetime: Duration = failure ? failureLifetime : .seconds(2)
        let expiry = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            guard !Task.isCancelled else { return }
            self?.dismiss(id)
        }
        finished.append((id, view, expiry))
        let sameKind = finished.filter { ($0.view is ProgressFailureView) == failure }
        if sameKind.count > 8 { dismiss(sameKind[0].id) }
    }

    private func dismiss(_ id: UUID) {
        guard let index = finished.firstIndex(where: { $0.id == id }) else { return }
        let item = finished.remove(at: index)
        item.expiry.cancel()
        item.view.removeFromSuperview()
        layoutRows()
    }

    private func cancelPendingShow() {
        pendingShow?.cancel()
        pendingShow = nil
    }

    private func scheduleShow() {
        guard window?.isVisible != true, pendingShow == nil else { return }
        pendingShow = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.pendingShow = nil
            if !self.active.isEmpty, let window = self.window, !window.isVisible {
                self.showPanel(window)
            }
        }
    }

    /// 字节速率：相邻两次投影的字节增量 / 时间增量
    private func rate(for p: OperationProjection) -> Double? {
        let now = Date()
        defer { rates[p.id] = (p.bytesDone, now) }
        guard let prev = rates[p.id] else { return nil }
        let dt = now.timeIntervalSince(prev.at)
        guard dt > 0.01, p.bytesDone >= prev.bytes else { return nil }
        return Double(p.bytesDone - prev.bytes) / dt
    }
}

/// 单操作行：kind 图标 + 进度条 + 当前文件 + 字节速率 + 取消按钮
@MainActor
final class ProgressRowView: NSView {
    var onCancel: (() -> Void)?

    private let icon = NSImageView()
    private let bar = NSProgressIndicator()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let cancelButton = NSButton()

    init(kind: OperationSpec.Kind) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        icon.image = NSImage(systemSymbolName: Self.symbol(kind),
                             accessibilityDescription: nil)
        icon.contentTintColor = .controlAccentColor
        bar.isIndeterminate = false
        bar.minValue = 0; bar.maxValue = 1
        bar.controlSize = .small
        title.font = .systemFont(ofSize: 11)
        title.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: 10)
        detail.textColor = .secondaryLabelColor
        cancelButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L10n.t("progress.cancel"))
        cancelButton.isBordered = false
        cancelButton.bezelStyle = .inline
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        cancelButton.toolTip = L10n.t("progress.cancel")

        for v in [icon, bar, title, detail, cancelButton] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.topAnchor.constraint(equalTo: topAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
            cancelButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            cancelButton.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            cancelButton.widthAnchor.constraint(equalToConstant: 20),
            bar.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            bar.trailingAnchor.constraint(equalTo: cancelButton.leadingAnchor, constant: -8),
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            title.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            title.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            title.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 2),
            detail.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            detail.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    @objc private func cancelTapped() {
        guard cancelButton.isEnabled else { return }
        cancelButton.isEnabled = false
        onCancel?()
    }

    func update(_ p: OperationProjection, rate: Double?, receipt: OperationReceipt? = nil) {
        if p.state.isTerminal {
            bar.stopAnimation(nil)
            bar.isIndeterminate = false
        }
        if p.bytesTotal > 0 {
            bar.isIndeterminate = false
            bar.doubleValue = min(1, Double(p.bytesDone) / Double(p.bytesTotal))
        } else if !p.state.isTerminal {
            bar.isIndeterminate = true
            bar.startAnimation(nil)
        }

        switch p.state {
        case .failed:
            return // 单独的 ProgressFailureView
        case .completed:
            bar.doubleValue = 1
            title.stringValue = (p.currentPath as NSString?)?.lastPathComponent ?? ""
            title.textColor = .labelColor
            if let receipt, !receipt.skippedSources.isEmpty {
                detail.stringValue = ProgressText.counts(receipt)
            } else {
                detail.stringValue = L10n.t("progress.done")
            }
            cancelButton.isHidden = true
        case .cancelled:
            title.stringValue = L10n.t("progress.cancelled")
            title.textColor = .secondaryLabelColor
            detail.stringValue = receipt.map(ProgressText.counts) ?? ""
            cancelButton.isHidden = true
        default:
            title.textColor = .labelColor
            title.stringValue = (p.currentPath as NSString?)?.lastPathComponent ?? L10n.t("progress.preparing")
            let counts = "\(p.filesDone)/\(max(p.filesTotal, p.filesDone))"
            let rateStr = rate.map { " · " + Formatters.size.string(fromByteCount: Int64($0)) + "/s" } ?? ""
            detail.stringValue = counts + rateStr
            cancelButton.isHidden = false
        }
    }

    private static func symbol(_ kind: OperationSpec.Kind) -> String {
        switch kind {
        case .copy: "doc.on.doc"
        case .move: "arrow.right"
        case .trash: "trash"
        case .duplicate: "plus.square.on.square"
        case .rename: "pencil"
        case .batchRename: "pencil"
        case .newFolder: "folder.badge.plus"
        case .newFile: "doc.badge.plus"
        case .compress: "doc.zipper"
        case .extract: "arrow.up.bin"
        case .delete: "trash.slash"      // 永久删除：带斜杠的桶，与「移到废纸篓」明显区分
        }
    }
}
