import AppKit

private extension GlobalHotkeyError {
    var message: String {
        switch self {
        case .invalid: L10n.t("settings.workspaceHotkey.modifier")
        case .conflict: L10n.t("settings.workspaceHotkey.conflict")
        case .unavailable: L10n.t("settings.workspaceHotkey.unavailable")
        }
    }
}

/// 嵌入现有「快捷键」页。下拉项保存 UUID；列表重排或切换设置页不改变录制目标。
@MainActor
final class WorkspaceHotkeySettingsView: NSStackView {
    private let picker = NSPopUpButton()
    private let recorder = SystemHotkeyRecorderButton(forWorkspace: true)
    private let clear = NSButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let hotkeys = WorkspaceHotkeys.shared

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 4
        let title = L10n.t("settings.workspaceHotkey.title")
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        addArrangedSubview(label)

        picker.setAccessibilityLabel(title)
        picker.target = self
        picker.action = #selector(selectionChanged)
        picker.widthAnchor.constraint(equalToConstant: 212).isActive = true
        picker.cell?.lineBreakMode = .byTruncatingMiddle
        recorder.setAccessibilityLabel(title)
        recorder.onChange = { [weak self] error in
            self?.refresh()
            if let error { self?.show(error) }
        }
        let tip = L10n.t("settings.workspaceHotkey.clear")
        clear.image = NSImage.officialSymbol("delete.left", fallback: "xmark.circle", accessibility: tip)
        clear.isBordered = false
        clear.toolTip = tip
        clear.target = self
        clear.action = #selector(clearSelected)
        let row = NSStackView(views: [picker, recorder, clear])
        row.orientation = .horizontal
        row.spacing = 8
        addArrangedSubview(row)
        status.font = .systemFont(ofSize: 11)
        status.widthAnchor.constraint(equalToConstant: 400).isActive = true
        addArrangedSubview(status)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(settingsOpened(_:)),
                               name: NSWindow.didBecomeKeyNotification, object: window)
            hotkeys.settings = self
            hotkeys.sync()
            refresh()
        } else if hotkeys.settings === self {
            hotkeys.settings = nil
        }
    }

    @objc private func settingsOpened(_ notification: Notification) {
        hotkeys.sync()
    }

    func refresh() {
        let old = recorder.workspaceID
        picker.removeAllItems()
        func add(_ id: UUID, _ title: String, _ path: String) {
            let suffix = hotkeys.shortcut(for: id).map { "   " + $0.display } ?? ""
            let item = NSMenuItem(title: title + suffix, action: nil, keyEquivalent: "")
            item.representedObject = id
            item.toolTip = path
            picker.menu?.addItem(item)
            if id == old { picker.select(item) }
        }
        for target in hotkeys.targets where !hotkeys.isAmbiguous(target.id) {
            let path = target.pane.tab.path
            add(target.id, L10n.f("settings.workspaceHotkey.tab", target.windowIndex + 1,
                                  target.paneIndex + 1, target.tabIndex + 1, (path as NSString).lastPathComponent), path)
        }
        for (id, path) in hotkeys.closed {
            add(id, L10n.f("settings.workspaceHotkey.closed", (path as NSString).abbreviatingWithTildeInPath), path)
        }
        if picker.numberOfItems == 0 { picker.addItem(withTitle: L10n.t("settings.workspaceHotkey.empty")) }
        if picker.indexOfSelectedItem < 0 { picker.selectItem(at: 0) }
        selectionChanged()
    }

    @objc private func selectionChanged() {
        let id = picker.selectedItem?.representedObject as? UUID
        picker.toolTip = picker.selectedItem?.toolTip
        if recorder.workspaceID != id { recorder.cancel() }
        recorder.workspaceID = id
        let ambiguous = id.map(hotkeys.isAmbiguous) == true
        recorder.isEnabled = id != nil && !ambiguous
        picker.isEnabled = id != nil
        clear.isEnabled = id.flatMap(hotkeys.shortcut) != nil
        recorder.refreshTitle()
        show(id.flatMap { hotkeys.failures[$0] })
        if ambiguous { status.stringValue = L10n.t("quickLaunch.workspaceUnavailable") }
    }

    @objc private func clearSelected() {
        guard let id = recorder.workspaceID else { return }
        hotkeys.clear(id)
        refresh()
    }

    private func show(_ error: GlobalHotkeyError?) {
        status.stringValue = error?.message ?? L10n.t("settings.workspaceHotkey.note")
        status.textColor = error == nil ? .secondaryLabelColor : .systemRed
    }
}

/// 所有录制器共享本地监听的生命周期，已注册的键由 Carbon 转交当前录制器。
@MainActor
class ShortcutRecordingButton: NSButton {
    private var monitor: Any?
    var isRecording: Bool { monitor != nil }
    var canRecord: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        bezelStyle = .rounded
        font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        target = self
        action = #selector(begin)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc func begin() {
        guard let window, !isRecording, canRecord else { return }
        GlobalHotkey.recorder?.cancel()
        GlobalHotkey.recorder = self
        image = nil
        title = L10n.t("settings.pressKey")
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowResigned(_:)),
                                                   name: name, object: window)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            guard let self else { return event }
            guard event.type == .keyDown, self.window?.isKeyWindow == true,
                  event.window == nil || event.window === self.window else {
                self.cancel()
                return event
            }
            if !event.isARepeat { self.receive(event) }
            return nil
        }
        if monitor == nil { cancel() }
    }

    func receive(_ event: NSEvent) {
        guard isRecording else { return }
        if event.keyCode == 53 { cancel() } else { record(event) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        cancel()
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { refreshTitle() }
    }

    @objc private func windowResigned(_ notification: Notification) { cancel() }

    func cancel() {
        guard GlobalHotkey.recorder === self else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        GlobalHotkey.recorder = nil
        refreshTitle()
    }

    func conflict() {
        cancel()
        Toast.show(GlobalHotkeyError.conflict.message, in: window)
    }

    func registeredKeyPressed(_ action: GlobalHotkeyRegistry.Action) { conflict() }
    func refreshTitle() {}
    func record(_ event: NSEvent) { cancel() }
}

@MainActor
final class SystemHotkeyRecorderButton: ShortcutRecordingButton {
    private let forWorkspace: Bool
    private let hotkeys: WorkspaceHotkeys
    var workspaceID: UUID?
    var onChange: ((GlobalHotkeyError?) -> Void)?
    override var canRecord: Bool { !forWorkspace || workspaceID != nil }

    init(forWorkspace: Bool = false, hotkeys: WorkspaceHotkeys = .shared) {
        self.forWorkspace = forWorkspace
        self.hotkeys = hotkeys
        super.init(frame: .zero)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 156).isActive = true
        refreshTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func refreshTitle() {
        guard !isRecording else { return }
        let shortcut = workspaceID.flatMap { hotkeys.shortcut(for: $0) }
        let display = forWorkspace ? shortcut?.display : GlobalHotkey.current?.display
        title = display ?? L10n.t("settings.globalHotkey.unset")
        if !forWorkspace {
            let unavailable = display != nil && !GlobalHotkey.registry.isRegistered(.toggle)
            toolTip = unavailable ? GlobalHotkeyError.unavailable.message : nil
            image = unavailable ? NSImage.officialSymbol("exclamationmark.triangle", fallback: "exclamationmark.circle",
                                                         accessibility: toolTip) : nil
            imagePosition = unavailable ? .imageLeading : .noImage
        }
    }

    private func finish(_ error: GlobalHotkeyError? = nil) {
        cancel()
        if let onChange { onChange(error) }
        else if let error { Toast.show(error.message, in: window) }
        else if GlobalHotkey.current != nil { Toast.show(L10n.t("toast.globalHotkeySet"), in: window) }
    }

    /// Carbon 会先截走已经注册的组合键，录制时不能因此跳转、隐藏窗口。
    override func registeredKeyPressed(_ action: GlobalHotkeyRegistry.Action) {
        let selected = workspaceID.map(GlobalHotkeyRegistry.Action.workspace) ?? .toggle
        if action == selected { cancel() } else { finish(.conflict) }
    }

    override func record(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection(GlobalHotkeyChord.supported)
        if event.keyCode == 51 && mods.isEmpty {
            if let workspaceID { hotkeys.clear(workspaceID) }
            else { GlobalHotkey.clear() }
            finish()
            return
        }
        let raw = event.keyCode == 51 ? "\u{8}" : event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers
        guard let key = raw,
              !key.isEmpty, !mods.isEmpty else { finish(.invalid); return }
        let code = UInt32(event.keyCode)
        var display = ""
        if mods.contains(.control) { display += "⌃" }
        if mods.contains(.option) { display += "⌥" }
        if mods.contains(.shift) { display += "⇧" }
        if mods.contains(.command) { display += "⌘" }
        display += Self.keyName(key)
        let shortcut = WorkspaceHotkey(mods: mods, code: code, key: key, display: display)
        if let workspaceID {
            do {
                try hotkeys.set(shortcut, for: workspaceID)
                finish()
            } catch { finish(error as? GlobalHotkeyError ?? .unavailable) }
        } else if KeyBindings.conflictsWithLocalShortcut(shortcut) || hotkeys.contains(shortcut.chord) {
            finish(.conflict)
        } else {
            finish(GlobalHotkey.set(mods: mods, keyCode: code, display: display) ? nil : .unavailable)
        }
    }

    private static func keyName(_ key: String) -> String {
        switch key {
        case "\u{8}", "\u{7F}": return "⌫"
        case " ": return L10n.t("settings.workspaceHotkey.space")
        case "\r", "\u{3}": return "↩"
        case "\t": return "⇥"
        case "\u{F700}": return "↑"
        case "\u{F701}": return "↓"
        case "\u{F702}": return "←"
        case "\u{F703}": return "→"
        default:
            if let value = key.unicodeScalars.first?.value, (0xF704...0xF726).contains(value) {
                return "F\(value - 0xF704 + 1)"
            }
            return key.uppercased()
        }
    }
}
