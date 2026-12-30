import AppKit
import Carbon.HIToolbox

/// Carbon 用虚拟键码区分按键。显示串、键盘布局、Caps Lock 都不参与全局键判重。
struct GlobalHotkeyChord: Equatable {
    static let supported: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    let mods: NSEvent.ModifierFlags
    let keyCode: UInt32

    init(mods: NSEvent.ModifierFlags, keyCode: UInt32) {
        self.mods = mods.intersection(Self.supported)
        self.keyCode = keyCode
    }

    var carbonMods: UInt32 {
        var result: UInt32 = 0
        if mods.contains(.command) { result |= UInt32(cmdKey) }
        if mods.contains(.option) { result |= UInt32(optionKey) }
        if mods.contains(.control) { result |= UInt32(controlKey) }
        if mods.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }
}

enum GlobalHotkeyError: Error, Equatable {
    case invalid, conflict, unavailable
}

/// 显示／隐藏和各工作区共享一个事件处理器。先注册再替换，失败时旧键仍然可用。
@MainActor
final class GlobalHotkeyRegistry {
    enum Action: Hashable { case toggle, workspace(UUID) }
    typealias Release = @MainActor () -> Void
    typealias Register = @MainActor (GlobalHotkeyChord, UInt32) throws -> Release

    private struct Registration {
        let chord: GlobalHotkeyChord
        let eventID: UInt32
        let release: Release
    }

    private let register: Register
    private var registrations: [Action: Registration] = [:]
    private var nextID: UInt32 = 1

    init(register: @escaping Register) { self.register = register }

    func bind(_ chord: GlobalHotkeyChord, to action: Action) throws {
        guard !chord.mods.isEmpty, chord.keyCode < 128 else { throw GlobalHotkeyError.invalid }
        if registrations[action]?.chord == chord { return }
        guard !registrations.values.contains(where: { $0.chord == chord }) else {
            throw GlobalHotkeyError.conflict
        }
        // 已排队的旧按键不可投递给刚设的新目标，即便它们用的是同一个组合键。
        let id = nextID
        nextID &+= 1
        let release = try register(chord, id)
        let new = Registration(chord: chord, eventID: id, release: release)
        registrations.updateValue(new, forKey: action)?.release()
    }

    func action(for eventID: UInt32) -> Action? {
        registrations.first { $0.value.eventID == eventID }?.key
    }

    func isRegistered(_ action: Action) -> Bool { registrations[action] != nil }

    func remove(_ action: Action) {
        registrations.removeValue(forKey: action)?.release()
    }

    func removeAll() {
        for action in registrations.keys { remove(action) }
    }
}

@MainActor
private enum CarbonHotkeys {
    nonisolated static let signature: OSType = 0x4E53_5043 // NSPC
    private static var handler: EventHandlerRef?
    private static var count = 0

    static func register(_ chord: GlobalHotkeyChord, id: UInt32) throws -> GlobalHotkeyRegistry.Release {
        // macOS 的符号快捷键不一定占用另一个 RegisterEventHotKey 注册项。
        var array: Unmanaged<CFArray>?
        if CopySymbolicHotKeys(&array) == noErr,
           let keys = array?.takeRetainedValue() as? [[String: Any]],
           keys.contains(where: {
               $0[kHISymbolicHotKeyEnabled as String] as? Bool == true &&
               $0[kHISymbolicHotKeyCode as String] as? UInt32 == chord.keyCode &&
               $0[kHISymbolicHotKeyModifiers as String] as? UInt32 == chord.carbonMods
           }) { throw GlobalHotkeyError.conflict }

        let target = GetEventDispatcherTarget()
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(target, { _, event, _ in
                var hotkey = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                        EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                                        nil, &hotkey) == noErr, hotkey.signature == CarbonHotkeys.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let id = hotkey.id
                Task { @MainActor in GlobalHotkey.pressed(id) }
                return noErr
            }, 1, &spec, nil, &handler)
            guard status == noErr, handler != nil else { throw GlobalHotkeyError.unavailable }
        }
        var ref: EventHotKeyRef?
        let key = EventHotKeyID(signature: signature, id: id)
        let status = RegisterEventHotKey(chord.keyCode, chord.carbonMods, key, target,
                                         UInt32(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            removeHandlerIfIdle()
            throw status == eventHotKeyExistsErr ? GlobalHotkeyError.conflict : GlobalHotkeyError.unavailable
        }
        count += 1
        return {
            UnregisterEventHotKey(ref)
            count -= 1
            removeHandlerIfIdle()
        }
    }

    private static func removeHandlerIfIdle() {
        if count == 0, let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }
}

/// 保留 M24 存储格式「modsRaw|keyCode|显示串」和前台隐藏／后台呼出语义。
@MainActor
enum GlobalHotkey {
    static let prefKey = "globalHotkey"
    static let registry = GlobalHotkeyRegistry(register: CarbonHotkeys.register)
    static weak var recorder: ShortcutRecordingButton?

    static var current: WorkspaceHotkey? {
        storedShortcut(UserDefaults.standard.string(forKey: prefKey))
    }

    /// 旧偏好只有物理键码和显示串。还原菜单使用的字符，不改变存储格式。
    static func storedShortcut(_ raw: String?) -> WorkspaceHotkey? {
        guard let raw else { return nil }
        let parts = raw.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let m = UInt(parts[0]), let k = UInt32(parts[1]) else { return nil }
        let display = String(parts[2])
        let name = String(display.drop(while: { "⌃⌥⇧⌘".contains($0) }))
        let key: String
        switch k {
        case 36: key = "\r"
        case 48: key = "\t"
        case 49: key = " "
        case 51: key = "\u{8}"
        case 76: key = "\u{3}"
        case 123: key = "\u{F702}"
        case 124: key = "\u{F703}"
        case 125: key = "\u{F701}"
        case 126: key = "\u{F700}"
        default:
            if name.first == "F", let number = Int(name.dropFirst()), (1...35).contains(number),
               let scalar = UnicodeScalar(0xF703 + number) {
                key = String(scalar)
            } else { key = name }
        }
        return WorkspaceHotkey(mods: .init(rawValue: m), code: k, key: key, display: display)
    }

    @discardableResult
    static func set(mods: NSEvent.ModifierFlags, keyCode: UInt32, display: String) -> Bool {
        let chord = GlobalHotkeyChord(mods: mods, keyCode: keyCode)
        let raw = "\(chord.mods.rawValue)|\(keyCode)|\(display)"
        do {
            guard let shortcut = storedShortcut(raw), !KeyBindings.conflictsWithLocalShortcut(shortcut),
                  !WorkspaceHotkeys.shared.contains(chord) else { return false }
            try registry.bind(chord, to: .toggle)
        } catch { return false }
        UserDefaults.standard.set(raw, forKey: prefKey)
        WorkspaceHotkeys.shared.revalidate()
        return true
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: prefKey)
        registry.remove(.toggle)
        WorkspaceHotkeys.shared.revalidate()
    }

    @discardableResult
    static func apply() -> Bool {
        apply(current, to: registry, conflicts: KeyBindings.conflictsWithLocalShortcut)
    }

    /// 恢复默认菜单项时本地快捷键优先。保留偏好，冲突消失即可重新注册。
    static func apply(_ shortcut: WorkspaceHotkey?, to registry: GlobalHotkeyRegistry,
                      conflicts: (WorkspaceHotkey) -> Bool) -> Bool {
        guard let shortcut else {
            registry.remove(.toggle)
            return true
        }
        guard !conflicts(shortcut) else {
            registry.remove(.toggle)
            return false
        }
        do {
            try registry.bind(shortcut.chord, to: .toggle)
            return true
        } catch { return false }
    }

    static func unregister() {
        recorder?.cancel()
        registry.removeAll()
    }

    static func routedAction(_ eventID: UInt32, in registry: GlobalHotkeyRegistry) -> GlobalHotkeyRegistry.Action? {
        guard let action = registry.action(for: eventID) else { return nil }
        if let recorder {
            recorder.registeredKeyPressed(action)
            return nil
        }
        return action
    }

    fileprivate static func pressed(_ eventID: UInt32) {
        guard let action = routedAction(eventID, in: registry) else { return }
        switch action {
        case .toggle: toggle()
        case .workspace(let id): WorkspaceHotkeys.shared.activate(id)
        }
    }

    /// 呼出/隐藏切换（热键回调；UISelfTest 直接调用作真效果断言）
    static func toggle() {
        if NSApp.isActive {
            NSApp.hide(nil)
        } else {
            NSApp.unhide(nil)
            NSApp.activate()
            // unhide 是异步的：此刻问 NSApp.windows 的 isVisible 一律还是 false，据此判断"有没有主窗"
            // 会误判成没有 → 每次热键呼出都多开一个空窗（慢机器上必现）。改问 AppDelegate 的窗口台账，
            // 它在 windowWillClose 里同步维护，是唯一同步可信的答案。
            let delegate = NSApp.delegate as? AppDelegate
            if delegate?.hasLiveMainWindow == true {
                delegate?.frontmostMainWindow?.makeKeyAndOrderFront(nil)
            } else {
                delegate?.openWindow(at: FileManager.default.homeDirectoryForCurrentUser)
            }
        }
    }
}
