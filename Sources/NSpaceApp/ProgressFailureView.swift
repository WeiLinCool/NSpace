import AppKit
import NSpaceContracts

enum ProgressText {
    static func get(_ key: String) -> String {
        NSLocalizedString(key, tableName: "ProgressFailure", comment: "")
    }

    static func counts(_ receipt: OperationReceipt) -> String {
        let completed = receipt.transferredItems.count
        let skipped = receipt.skippedSources.count
        if receipt.failures.isEmpty {
            return String(format: get("transfer.skipped"), completed, skipped)
        }
        return String(format: get("transfer.counts"), completed, skipped, receipt.failures.count)
    }
}

/// 只读回执没有原始命令、目标身份及冲突裁决。恢复由用户核对后重新选择，不提供整批重放。
@MainActor
final class ProgressFailureView: NSStackView {
    var onDismiss: (() -> Void)?
    var onResize: (() -> Void)?

    private let items: [OperationFailure]
    private let details = NSTextField(wrappingLabelWithString: "")
    private let expand = NSButton()
    private var expanded = false

    init(projection p: OperationProjection, receipt: OperationReceipt?, message: String, errorClass: ErrorClass) {
        items = receipt?.failures ?? []
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        orientation = .vertical
        alignment = .leading
        spacing = 4

        let transfer = p.kind == .copy || p.kind == .move || p.kind == .duplicate
        // 取消前若已有真实失败，内核仍提交 failed。两种信息都保留，只列回执确认的失败项。
        let partial = transfer && receipt?.transferredItems.isEmpty == false
        var heading = ProgressText.get((partial ? "partial." : "failed.") + p.kind.rawValue)
        if receipt?.wasCancelled == true {
            heading += "  ·  " + L10n.t("progress.cancelled")
        }
        if transfer, let receipt, partial || !receipt.skippedSources.isEmpty || items.count > 1 {
            heading += "  ·  " + ProgressText.counts(receipt)
        }
        let title = NSTextField(labelWithString: heading)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = partial ? .systemOrange : .systemRed
        title.lineBreakMode = .byTruncatingTail
        title.toolTip = heading
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let close = NSButton()
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        close.imagePosition = .imageOnly
        close.target = self
        close.action = #selector(dismiss)
        close.isBordered = false
        close.toolTip = ProgressText.get("dismiss")
        close.setAccessibilityLabel(close.toolTip)
        close.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let header = NSStackView(views: [title, close])
        header.distribution = .fill
        addArrangedSubview(header)

        let advice: String
        switch (errorClass, p.kind) {
        case (.logic, _): advice = "review"
        case (_, .move), (_, .copy), (_, .duplicate): advice = "recover.transfer"
        case (_, .trash), (_, .delete): advice = "review"
        default: advice = "recover.other"
        }
        let recovery = NSTextField(wrappingLabelWithString: ProgressText.get(advice))
        recovery.textColor = .secondaryLabelColor
        for label in [details, recovery] {
            label.font = .systemFont(ofSize: 12)
            label.isSelectable = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        addArrangedSubview(details)
        addArrangedSubview(recovery)
        for view in [header, details, recovery] {
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }

        if items.isEmpty {
            // currentPath 是最后的进度，可能是已经成功的项，不把它标为失败源。
            let last = p.currentPath.map { "\n" + ProgressText.get("lastPath") + " " + $0 } ?? ""
            details.stringValue = message + last
        } else {
            expand.bezelStyle = .inline
            expand.target = self
            expand.action = #selector(togglePaths)
            addArrangedSubview(expand)
            updateDetails()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    @objc private func dismiss() { onDismiss?() }

    @objc private func togglePaths() {
        expanded.toggle()
        updateDetails()
        onResize?()
    }

    private func updateDetails() {
        expand.title = ProgressText.get(expanded ? "collapse" : "showPaths")
        details.maximumNumberOfLines = expanded ? 0 : 6
        let visible = items.prefix(expanded ? items.count : 3)
        details.stringValue = visible.map {
            let name = expanded ? $0.url.path : $0.url.lastPathComponent
            return name + " — " + $0.message
        }.joined(separator: "\n")
    }
}
