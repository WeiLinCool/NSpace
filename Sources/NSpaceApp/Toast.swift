import AppKit

/// L1 轻量吐司（方法论三级通知模型）：非阻断成功反馈，2s 自动隐退。
/// 用于"已拷贝路径/已拷贝 N 项/已添加书签"这类操作确认——消除"操作后界面死寂"。
@MainActor
enum Toast {
    enum ID: Equatable {
        case cancelledPaste(Int)
    }

    private final class Pill: NSVisualEffectView {
        var messageID: Toast.ID?
    }

    private static func current(in window: NSWindow?) -> Pill? {
        window?.contentView?.subviews.first { $0 is Pill } as? Pill
    }

    static func dismiss(_ id: ID, in window: NSWindow?) {
        guard let pill = current(in: window), pill.messageID == id else { return }
        pill.removeFromSuperview()
    }

    static func show(_ text: String, in window: NSWindow?, id: ID? = nil) {
        guard let contentView = window?.contentView else { return }
        current(in: window)?.removeFromSuperview()

        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        let pill = Pill()
        pill.messageID = id
        pill.material = .hudWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 16
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(label)
        contentView.addSubview(pill)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -8),
            pill.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            pill.bottomAnchor.constraint(equalTo: contentView.safeAreaLayoutGuide.bottomAnchor, constant: -32),
        ])
        pill.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            pill.animator().alphaValue = 1
        }
        // 计时和动画只操作创建时的控件，不查找或移除后来显示的提示。
        Task { @MainActor [weak pill] in
            try? await Task.sleep(for: .seconds(2))
            guard let pill, pill.superview != nil else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.3
                pill.animator().alphaValue = 0
            }, completionHandler: {
                Task { @MainActor in pill.removeFromSuperview() }
            })
        }
    }
}
