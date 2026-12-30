import AppKit
import NSpaceContracts

// MARK: - 决议状态机（纯逻辑 seam：UI 与 UISelfTest 共用，无 AppKit 依赖，可 headless 断言）

/// 逐冲突推进的决议状态机。checkbox 勾选时按「目标文件夹」批量：
/// 一次决议套用到当前冲突所属文件夹内的全部未决冲突；跨文件夹需分别决议（面板逐文件夹再现）。
struct ConflictDecisionMachine {
    let conflicts: [FileConflict]
    private(set) var decisions: [URL: ConflictDecision] = [:]
    private(set) var cancelled = false

    init(_ conflicts: [FileConflict]) { self.conflicts = conflicts }

    /// 首个尚未决议的冲突（决议后自然推进；批量后跳过整个文件夹）
    var currentConflict: FileConflict? {
        cancelled ? nil : conflicts.first { decisions[$0.source] == nil }
    }
    var isComplete: Bool { cancelled || currentConflict == nil }
    /// nil = 用户取消整个操作（契约：ConflictArbiter 返回 nil）
    var result: [URL: ConflictDecision]? { cancelled ? nil : decisions }

    private func folderKey(_ c: FileConflict) -> String {
        c.existing.deletingLastPathComponent().standardizedFileURL.path
    }

    /// 仅决议当前这一条（未勾 checkbox）
    mutating func decideCurrent(_ d: ConflictDecision) {
        guard let c = currentConflict else { return }
        decisions[c.source] = d
    }

    /// 批量决议：当前冲突所属文件夹内全部未决冲突套用同一决议（勾了 checkbox）。
    /// checkbox 一次只作用于一个文件夹——多文件夹冲突需多次（面板逐文件夹再现）。
    mutating func decideCurrentFolder(_ d: ConflictDecision) {
        guard let c = currentConflict else { return }
        let key = folderKey(c)
        for x in conflicts where decisions[x.source] == nil && folderKey(x) == key {
            decisions[x.source] = d
        }
    }

    mutating func cancel() { cancelled = true }
}

// MARK: - 冲突裁决 Arbiter（内核经此在活动窗口就地弹自绘 sheet）

@MainActor
final class ConflictSheet: ConflictArbiter {
    private let hostWindow: (UUID) -> NSWindow?

    // 进度浮窗也可能成为 keyWindow。只在开始裁决时选择一次宿主。
    init(hostWindow: @escaping (UUID) -> NSWindow? = { _ in NSApp.mainWindow ?? NSApp.keyWindow }) {
        self.hostWindow = hostWindow
    }

    func arbitrate(operation id: UUID, conflicts: [FileConflict]) async -> [URL: ConflictDecision]? {
        guard !Task.isCancelled else { return nil }
        guard !conflicts.isEmpty else { return [:] }
        guard let host = hostWindow(id) else { return nil }
        return await ConflictSheetController(conflicts: conflicts, host: host).resolve()
    }

    // MARK: UISelfTest headless seam（绝不弹真模态——看门狗会挂死；只驱动决议状态机验批量/推进/取消）

    /// 逐动作驱动状态机，回终局决议；action：("item", d) 决议当前 / ("folder", d) 批量本文件夹 / ("cancel", _)
    @MainActor
    static func uiTestResolve(_ conflicts: [FileConflict],
                              actions: [(String, ConflictDecision?)]) -> [URL: ConflictDecision]? {
        var m = ConflictDecisionMachine(conflicts)
        for (kind, decision) in actions where !m.isComplete {
            switch kind {
            case "item":   if let d = decision { m.decideCurrent(d) }
            case "folder": if let d = decision { m.decideCurrentFolder(d) }
            case "cancel": m.cancel()
            default: break
            }
        }
        return m.result
    }

    /// 面板出现次数（= 需要用户逐次拍板的文件夹数，勾 checkbox 情形）：逐文件夹批量直到全决。
    @MainActor
    static func uiTestFolderPromptCount(_ conflicts: [FileConflict], batchDecision: ConflictDecision) -> Int {
        var m = ConflictDecisionMachine(conflicts)
        var prompts = 0
        while !m.isComplete { prompts += 1; m.decideCurrentFolder(batchDecision) }
        return prompts
    }

    /// 无模态构建并配置首冲突的面板供截图/断言（人眼终审自绘布局；不 beginSheet，不进模态）
    @MainActor
    static func uiTestPanel(_ conflicts: [FileConflict], host: NSWindow) -> NSWindow? {
        ConflictSheetController.uiTestPanel(conflicts, host: host)
    }
}

// MARK: - 自绘 sheet 控制器（三按钮右对齐 取消/合并/替换 + 左下「应用到此文件夹」checkbox；QSpace 观感）

@MainActor
private final class ConflictSheetController: NSObject {
    private let panel: NSPanel
    private let hostWindow: NSWindow
    private var machine: ConflictDecisionMachine
    private var continuation: CheckedContinuation<[URL: ConflictDecision]?, Never>?

    // 内容控件（逐冲突重配置）
    private let titleLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(labelWithString: "")
    private let srcIcon = NSImageView()
    private let srcLabel = NSTextField(labelWithString: "")
    private let dstIcon = NSImageView()
    private let dstLabel = NSTextField(labelWithString: "")
    private let applyFolderCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let renameRow = NSStackView()
    private let renameField = NSTextField()
    private let renameApplyButton = NSButton(title: "", target: nil, action: nil)
    private var skipButton: NSButton?
    private var renameButton: NSButton?
    private var mergeButton: NSButton?
    private var keepBothButton: NSButton?
    private var currentConflict: FileConflict?

    init(conflicts: [FileConflict], host: NSWindow) {
        self.hostWindow = host
        self.machine = ConflictDecisionMachine(conflicts)
        self.panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 248),
                             styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        buildContent()
    }

    /// 每次裁决独立持有自己的面板。取消只捕获这一次请求，即使宿主已切换或再次弹窗。
    func resolve() async -> [URL: ConflictDecision]? {
        guard let conflict = machine.currentConflict else { return machine.result }
        configure(for: conflict)
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                guard !Task.isCancelled else { finish(nil, endSheet: false); return }
                for window in [hostWindow, panel] {
                    NotificationCenter.default.addObserver(self, selector: #selector(windowClosing),
                                                           name: NSWindow.willCloseNotification, object: window)
                }
                hostWindow.beginSheet(panel) { [weak self] _ in
                    self?.finish(nil, endSheet: false)
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(nil) }
        }
        return Task.isCancelled ? nil : result
    }

    @objc private func windowClosing(_ notification: Notification) { finish(nil) }

    /// UISelfTest：无模态构建并配置首冲突，返回面板窗口供截图/断言（不 beginSheet）
    static func uiTestPanel(_ conflicts: [FileConflict], host: NSWindow) -> NSWindow? {
        guard let first = conflicts.first else { return nil }
        let c = ConflictSheetController(conflicts: conflicts, host: host)
        c.configure(for: first)
        c.panel.layoutIfNeeded()
        return c.panel
    }

    // MARK: 逐冲突重配置

    private func configure(for conflict: FileConflict) {
        currentConflict = conflict
        titleLabel.stringValue = L10n.f("conflict.title", conflict.existing.lastPathComponent)
        messageLabel.stringValue = L10n.t("conflict.message")
        configureRow(icon: srcIcon, label: srcLabel, title: L10n.t("conflict.source"), url: conflict.source)
        configureRow(icon: dstIcon, label: dstLabel, title: L10n.t("conflict.existing"), url: conflict.existing)
        // 合并仅对「双方都是目录」有意义；文件冲突禁用
        mergeButton?.isEnabled = conflict.bothDirectories
        keepBothButton?.isEnabled = true
        skipButton?.isEnabled = true
        renameButton?.isEnabled = true
        renameRow.isHidden = true
        renameField.stringValue = conflict.existing.lastPathComponent
        renameApplyButton.isEnabled = false
        applyFolderCheck.state = .off
    }

    private func configureRow(icon: NSImageView, label: NSTextField, title: String, url: URL) {
        icon.image = NSWorkspace.shared.icon(forFile: url.path)
        icon.image?.size = NSSize(width: 20, height: 20)
        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
        let sizeStr: String = (vals?.isDirectory == true)
            ? "—" : (vals?.fileSize).map { Formatters.size.string(fromByteCount: Int64($0)) } ?? "—"
        let dateStr = vals?.contentModificationDate.map { Formatters.relativeDate($0) } ?? "—"
        label.stringValue = "\(title)   \(dateStr) · \(sizeStr)"
    }

    // MARK: 动作（勾 checkbox → 批量本文件夹；否则只决当前）

    @objc private func onReplace() { apply(.replace) }
    @objc private func onMerge() { apply(.mergeFolders) }
    @objc private func onKeepBoth() { apply(.keepBoth) }
    @objc private func onSkip() { apply(.skip) }
    @objc private func onRenameToggle() {
        let show = renameRow.isHidden
        renameRow.isHidden = !show
        if show {
            panel.makeFirstResponder(renameField)
            renameField.selectText(nil)
            refreshRenameApplyEnabled()
        }
    }
    @objc private func onRenameApply() {
        let name = renameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRenameValid(name) else { NSSound.beep(); return }
        apply(.rename(name))
    }
    @objc private func onCancel() { finish(nil) }

    private func isRenameValid(_ name: String) -> Bool {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return false }
        if let existing = currentConflict?.existing.lastPathComponent, name == existing { return false }
        return true
    }

    private func refreshRenameApplyEnabled() {
        let name = renameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        renameApplyButton.isEnabled = isRenameValid(name)
    }

    private func apply(_ d: ConflictDecision) {
        guard continuation != nil else { return }
        if applyFolderCheck.state == .on { machine.decideCurrentFolder(d) } else { machine.decideCurrent(d) }
        if let next = machine.currentConflict { configure(for: next) } else { finish(machine.result) }
    }

    private func finish(_ decisions: [URL: ConflictDecision]?, endSheet: Bool = true) {
        // endSheet 可能同步回调。先取走唯一的恢复权，再触碰 AppKit。
        guard let continuation else { return }
        self.continuation = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        if endSheet { hostWindow.endSheet(panel) }
        panel.orderOut(nil)
        continuation.resume(returning: decisions)
    }

    // MARK: 布局构建（4pt 网格；保留 M27 四按钮 + 跳过/自定义重命名）

    private func buildContent() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 248))

        titleLabel.font = .boldSystemFont(ofSize: 13)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.font = .systemFont(ofSize: 11)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.maximumNumberOfLines = 2

        for lb in [srcLabel, dstLabel] {
            lb.font = .systemFont(ofSize: 11)
            lb.textColor = .secondaryLabelColor
            lb.lineBreakMode = .byTruncatingMiddle
        }

        applyFolderCheck.title = L10n.t("conflict.applyFolder")
        applyFolderCheck.font = .systemFont(ofSize: 11)

        renameField.font = .systemFont(ofSize: 12)
        renameField.placeholderString = L10n.t("conflict.renamePlaceholder")
        renameField.delegate = self
        renameApplyButton.title = L10n.t("conflict.renameApply")
        renameApplyButton.bezelStyle = .rounded
        renameApplyButton.target = self
        renameApplyButton.action = #selector(onRenameApply)
        renameRow.orientation = .horizontal
        renameRow.spacing = 8
        renameRow.isHidden = true
        renameRow.addArrangedSubview(renameField)
        renameRow.addArrangedSubview(renameApplyButton)

        let cancelB = makeButton("conflict.cancel", #selector(onCancel)); cancelB.keyEquivalent = "\u{1b}"
        let skipB = makeButton("conflict.skip", #selector(onSkip)); skipButton = skipB
        let renameB = makeButton("conflict.rename", #selector(onRenameToggle)); renameButton = renameB
        let mergeB = makeButton("conflict.merge", #selector(onMerge)); mergeButton = mergeB
        let keepBothB = makeButton("conflict.keepBoth", #selector(onKeepBoth)); keepBothButton = keepBothB
        let replaceB = makeButton("conflict.replace", #selector(onReplace)); replaceB.keyEquivalent = "\r"
        let buttonStack = NSStackView(views: [cancelB, skipB, renameB, mergeB, keepBothB, replaceB])
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 8

        for v in [titleLabel, messageLabel, srcIcon, srcLabel, dstIcon, dstLabel, renameRow, applyFolderCheck, buttonStack] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }

        let pad: CGFloat = 20
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: pad),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            titleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -pad),

            messageLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            messageLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            messageLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -pad),

            srcIcon.topAnchor.constraint(equalTo: messageLabel.bottomAnchor, constant: 16),
            srcIcon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            srcIcon.widthAnchor.constraint(equalToConstant: 20),
            srcIcon.heightAnchor.constraint(equalToConstant: 20),
            srcLabel.centerYAnchor.constraint(equalTo: srcIcon.centerYAnchor),
            srcLabel.leadingAnchor.constraint(equalTo: srcIcon.trailingAnchor, constant: 8),
            srcLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -pad),

            dstIcon.topAnchor.constraint(equalTo: srcIcon.bottomAnchor, constant: 8),
            dstIcon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            dstIcon.widthAnchor.constraint(equalToConstant: 20),
            dstIcon.heightAnchor.constraint(equalToConstant: 20),
            dstLabel.centerYAnchor.constraint(equalTo: dstIcon.centerYAnchor),
            dstLabel.leadingAnchor.constraint(equalTo: dstIcon.trailingAnchor, constant: 8),
            dstLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -pad),

            renameRow.topAnchor.constraint(equalTo: dstIcon.bottomAnchor, constant: 12),
            renameRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            renameRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -pad),

            applyFolderCheck.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            applyFolderCheck.bottomAnchor.constraint(equalTo: buttonStack.topAnchor, constant: -12),
            buttonStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -pad),
            buttonStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -pad),
        ])
        panel.contentView = root
    }

    private func makeButton(_ key: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: L10n.t(key), target: self, action: action)
        b.bezelStyle = .rounded
        return b
    }
}

extension ConflictSheetController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        refreshRenameApplyEnabled()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)), renameApplyButton.isEnabled {
            onRenameApply()
            return true
        }
        return false
    }
}
