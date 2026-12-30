import AppKit

/// App 版本读取（唯一读取点）：走 Bundle.main 的 Info.plist（.app 包内由 build-app.sh 注入
/// CFBundleShortVersionString=VERSION / CFBundleVersion=git 提交数）。
/// 裸二进制（swift run 开发态）无 Info.plist 时回退占位，不崩。
@MainActor
enum AppVersion {
    /// 短版本号（如 "0.9.3"）；缺省回退 "0.0.0"
    static var shortVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "0.0.0"
    }
}

/// 只在有可用更新时显示图标。收起时把宽度还给工作区标签。
@MainActor
final class VersionBadgeView: NSButton {
    var onClick: (() -> Void)?
    private lazy var buttonWidth = widthAnchor.constraint(equalToConstant: 0)

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let hint = L10n.t("badge.updateAvailableGeneric")
        image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: hint)
        title = ""
        imagePosition = .imageOnly
        symbolConfiguration = .init(pointSize: 14, weight: .medium)
        bezelStyle = .accessoryBarAction
        showsBorderOnlyWhileMouseInside = true
        toolTip = hint
        target = self
        action = #selector(installUpdate)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([buttonWidth, heightAnchor.constraint(equalToConstant: 24)])
        setUpdateAvailable(false)
        refreshTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshTheme),
                                               name: .nspaceThemeChanged, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("代码构建 UI，无 xib") }

    func setUpdateAvailable(_ available: Bool) {
        isHidden = !available
        isEnabled = available
        buttonWidth.constant = available ? 24 : 0
    }

    @objc private func installUpdate() { onClick?() }
    @objc private func refreshTheme() { contentTintColor = Theme.accent }
}
