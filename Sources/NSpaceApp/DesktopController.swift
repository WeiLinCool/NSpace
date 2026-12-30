import AppKit

/// 在一个屏幕上只放一个小窗。保留拖动后的位置，屏幕拔掉、Dock 改边时收回可见区。
enum DesktopPlacement {
    static func frame(in screens: [NSRect], preserving previous: NSRect?) -> NSRect? {
        let available = screens.filter { $0.width >= 344 && $0.height >= 264 }
        guard var screen = available.first else { return nil }
        if let previous {
            var largest: CGFloat = 0
            for candidate in available {
                let overlap = previous.intersection(candidate)
                guard !overlap.isNull, overlap.width * overlap.height > largest else { continue }
                largest = overlap.width * overlap.height
                screen = candidate
            }
        }
        let area = screen.insetBy(dx: 12, dy: 12)
        let width = min(400, floor(area.width / 4) * 4)
        let height = min(480, floor(area.height / 4) * 4)
        let origin = previous.flatMap { $0.intersects(screen) ? $0.origin : nil }
        return NSRect(x: min(max(origin?.x ?? area.minX, area.minX), area.maxX - width),
                      y: min(max(origin?.y ?? area.maxY - height, area.minY), area.maxY - height),
                      width: width, height: height)
    }
}

/// 只在自己的小窗内接收点击。点击后独立承接主窗口响应链，避免删除等未实现的命令
/// 回落到背后某个窗格的选中项。显示、刷新、换屏均不主动成为 key 或激活应用。
private final class DesktopWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func performClose(_ sender: Any?) { close() }
}

/// 由宿主持有。初始关闭，宿主可显式恢复上次的开关；shutdown 不改用户选择。
/// 关闭只保留进程内的摆放位置，重新开启总是从用户指定的根目录开始。
@MainActor
final class DesktopController: NSObject, NSWindowDelegate, NSMenuItemValidation {
    private(set) var isEnabled = false
    var onEnabledChange: ((Bool) -> Void)?

    private let directory: () -> URL
    private let coordinator: () -> FileOpsCoordinator?
    private let openInNSpace: (URL, URL?) -> Void
    private let screenFrames: () -> [NSRect]
    private let present: (NSWindow) -> Void
    private var window: DesktopWindow?
    private var previousFrame: NSRect?
    private var browser: DesktopBrowserController? { window?.contentViewController as? DesktopBrowserController }

    init(directory: @escaping () -> URL = { .desktopDirectory },
         coordinator: @escaping () -> FileOpsCoordinator?,
         openInNSpace: @escaping (URL, URL?) -> Void,
         screenFrames: @escaping () -> [NSRect] = {
             let screens = NSScreen.screens
             guard let main = NSScreen.main else { return screens.map(\.visibleFrame) }
             return [main.visibleFrame] + screens.filter { $0 !== main }.map(\.visibleFrame)
         },
         present: @escaping (NSWindow) -> Void = { $0.orderFront(nil) }) {
        self.directory = directory
        self.coordinator = coordinator
        self.openInNSpace = openInNSpace
        self.screenFrames = screenFrames
        self.present = present
    }

    @objc func toggleDesktop(_ sender: Any?) { setEnabled(!isEnabled) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(toggleDesktop(_:)) else { return false }
        menuItem.state = isEnabled ? .on : .off
        return true
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if enabled {
            isEnabled = true
            NotificationCenter.default.addObserver(self, selector: #selector(arrangeWindow),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            arrangeWindow()
        } else {
            shutdown()
        }
        onEnabledChange?(enabled)
    }

    func shutdown() {
        isEnabled = false
        NotificationCenter.default.removeObserver(self)
        detachWindow()?.close()
    }

    private func detachWindow() -> NSWindow? {
        guard let window else { return nil }
        previousFrame = window.frame
        window.delegate = nil
        browser?.stop()
        window.contentViewController = nil
        self.window = nil
        return window
    }

    @objc func arrangeWindow() {
        guard isEnabled else { return }
        guard let frame = DesktopPlacement.frame(in: screenFrames(), preserving: window?.frame ?? previousFrame) else {
            // 屏幕切换期间可能暂时没有可用显示器。等系统通知再恢复，不轮询。
            detachWindow()?.close()
            return
        }
        if let window {
            if window.frame != frame { window.setFrame(frame, display: true) }
            return
        }
        let browser = DesktopBrowserController(root: directory(), coordinator: coordinator, openInNSpace: openInNSpace)
        let panel = DesktopWindow(contentRect: frame, styleMask: [.borderless, .closable],
                                  backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isExcludedFromWindowsMenu = true
        panel.tabbingMode = .disallowed
        panel.animationBehavior = .none
        panel.hasShadow = false
        // 只在这块可拖动区域高于 Finder 图标层，普通应用窗口仍在上方。
        panel.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        panel.title = DesktopText.toggle
        panel.contentViewController = browser
        panel.initialFirstResponder = browser.collection
        panel.setFrame(frame, display: false)
        window = panel
        panel.delegate = self
        present(panel)
        updateVisibility()
    }

    private func updateVisibility() {
        guard let window else { return }
        browser?.setVisible(window.isVisible && window.occlusionState.contains(.visible))
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { updateVisibility() }

    func windowDidBecomeKey(_ notification: Notification) {
        browser?.location.textColor = .labelColor
    }

    func windowDidResignKey(_ notification: Notification) {
        browser?.location.textColor = .secondaryLabelColor
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        _ = detachWindow()
        setEnabled(false)
    }
}
