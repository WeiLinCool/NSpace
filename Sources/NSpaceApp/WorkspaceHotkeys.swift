import AppKit
import SessionStore

/// 只在用户录制后保存。key 用于和应用内菜单判重，系统注册只用 chord。
struct WorkspaceHotkey: Codable, Equatable {
    private let modifiers: UInt
    let code: UInt32
    let key: String
    let display: String

    init(mods: NSEvent.ModifierFlags, code: UInt32, key: String, display: String) {
        modifiers = mods.intersection(GlobalHotkeyChord.supported).rawValue
        self.code = code
        self.key = key.lowercased()
        self.display = display
    }

    var chord: GlobalHotkeyChord {
        GlobalHotkeyChord(mods: .init(rawValue: modifiers), keyCode: code)
    }

    var valid: Bool {
        !key.isEmpty && !display.isEmpty && !chord.mods.isDisjoint(with: [.command, .option, .control])
    }

    func matches(key: String, mods: NSEvent.ModifierFlags) -> Bool {
        guard !key.isEmpty, mods.intersection(GlobalHotkeyChord.supported) == chord.mods else { return false }
        return key.lowercased() == self.key || (code == 51 && key == "\u{8}")
    }
}

extension KeyBindings {
    /// 同时覆盖可改键的命令（含 ⌘1…9 和非菜单的循环键）及系统编辑、退出等固定菜单项。
    static func conflictsWithLocalShortcut(_ shortcut: WorkspaceHotkey) -> Bool {
        if hasLocalBinding(shortcut) { return true }
        func conflicts(in menu: NSMenu) -> Bool {
            for item in menu.items {
                var mods = item.keyEquivalentModifierMask
                let key = item.keyEquivalent
                if key != key.lowercased() { mods.insert(.shift) }
                if shortcut.matches(key: key, mods: mods) { return true }
                if let child = item.submenu, conflicts(in: child) { return true }
            }
            return false
        }
        return NSApp?.mainMenu.map(conflicts) ?? false
    }

    static func conflictsWithWorkspaceHotkey(_ shortcut: WorkspaceHotkey) -> Bool {
        if GlobalHotkey.current?.chord == shortcut.chord { return true }
        return conflictsWithLocalShortcut(shortcut)
    }
}

extension Preferences {
    static var workspaceHotkeysData: Data? {
        get { UserDefaults.standard.data(forKey: "workspaceHotkeys.v1") }
        set { UserDefaults.standard.set(newValue, forKey: "workspaceHotkeys.v1") }
    }
}

/// 当前会话中的地址随时会变，UUID 才是绑定对象。整窗关闭后保留最后的 SessionPane 供重开。
struct WorkspaceHotkeyTarget: Equatable {
    let id: UUID
    let owner: ObjectIdentifier
    let windowIndex: Int
    let paneIndex: Int
    let tabIndex: Int
    let pane: SessionPane

    /// 工作区条只显示活动窗格，快照还包括收起的窗格；直接复用会话的按列投影。
    static func collect(_ snapshot: SessionWorkspaces, owner: ObjectIdentifier, windowIndex: Int,
                        identity: (SessionTab) -> UUID?) -> [Self] {
        let count = snapshot.secondaryPaneTabs.map { $0.count + 1 }
            ?? snapshot.workspaces.map { $0.panes.count }.max() ?? 0
        var result = [Self]()
        for p in 0..<min(count, PaneLayout.quad.paneCount) {
            for (t, pane) in snapshot.tabs(forPane: p).tabs.enumerated() {
                guard let id = identity(pane.tab) else { continue }
                result.append(Self(id: id, owner: owner, windowIndex: windowIndex,
                                   paneIndex: p, tabIndex: t, pane: pane))
            }
        }
        return result
    }

    func revealingLayout(from layout: PaneLayout) -> PaneLayout {
        guard paneIndex >= layout.paneCount else { return layout }
        switch paneIndex {
        case 1: return .dualH
        case 2: return .tripleH
        default: return .quad
        }
    }
}

@MainActor
final class WorkspaceHotkeys {
    static let shared = WorkspaceHotkeys(registry: GlobalHotkey.registry,
                                         conflicts: KeyBindings.conflictsWithWorkspaceHotkey,
                                         persistIdentity: { (NSApp.delegate as? AppDelegate)?.persistWorkspaceIDs([$0]) == true },
                                         save: { Preferences.workspaceHotkeysData = $0 })

    private struct Saved: Codable {
        let shortcut: WorkspaceHotkey
        var pane: SessionPane
        // 可解码旧偏好。修复会话后旧 ID 不再存活，不能据此把它当作普通关窗重开。
        var ambiguous: Bool?
    }

    enum Destination: Equatable {
        case live(WorkspaceHotkeyTarget)
        case reopen(SessionPane)

        var pane: SessionPane {
            switch self {
            case .live(let target): target.pane
            case .reopen(let pane): pane
            }
        }
    }

    private let registry: GlobalHotkeyRegistry
    private let conflicts: @MainActor (WorkspaceHotkey) -> Bool
    private let persistIdentity: @MainActor (UUID) -> Bool
    private let save: @MainActor (Data?) -> Void
    private var saved: [UUID: Saved] = [:]
    private var ambiguousIDs = Set<UUID>()
    private var uniqueTargets: [UUID: WorkspaceHotkeyTarget] = [:]
    private(set) var failures: [UUID: GlobalHotkeyError] = [:]
    private(set) var targets: [WorkspaceHotkeyTarget] = []
    private var windows: () -> [MainWindowController] = { [] }
    private var idPath: KeyPath<SessionTab, UUID?>?
    weak var settings: WorkspaceHotkeySettingsView?

    init(registry: GlobalHotkeyRegistry, conflicts: @escaping @MainActor (WorkspaceHotkey) -> Bool,
         persistIdentity: @escaping @MainActor (UUID) -> Bool = { _ in true },
         save: @escaping @MainActor (Data?) -> Void) {
        self.registry = registry
        self.conflicts = conflicts
        self.persistIdentity = persistIdentity
        self.save = save
    }

    func shortcut(for id: UUID) -> WorkspaceHotkey? { saved[id]?.shortcut }

    func isAmbiguous(_ id: UUID) -> Bool { ambiguousIDs.contains(id) }

    /// 保留原设置让用户显式清除。即使下次只剩一个同号标签，仍然无法证明它是原对象。
    func rejectAmbiguousIDs(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        ambiguousIDs.formUnion(ids)
        var changed = false
        for id in ids {
            uniqueTargets[id] = nil
            guard saved[id] != nil else { continue }
            registry.remove(.workspace(id))
            failures[id] = .unavailable
            if saved[id]?.ambiguous != true {
                saved[id]?.ambiguous = true
                changed = true
            }
        }
        if changed { persist() }
    }

    func contains(_ chord: GlobalHotkeyChord) -> Bool {
        saved.values.contains { $0.shortcut.chord == chord }
    }

    func hasBinding(in owner: ObjectIdentifier) -> Bool {
        targets.contains { $0.owner == owner && saved[$0.id] != nil }
    }

    var closed: [(id: UUID, path: String)] {
        saved.filter { uniqueTargets[$0.key] == nil }
            .map { ($0.key, $0.value.pane.tab.path) }
            .sorted { $0.0.uuidString < $1.0.uuidString }
    }

    private func persist() {
        if saved.isEmpty { save(nil) }
        else if let data = try? PropertyListEncoder().encode(saved) { save(data) }
    }

    private func register(_ shortcut: WorkspaceHotkey, for id: UUID, checkpoint: Bool = false) throws {
        guard !isAmbiguous(id) else { throw GlobalHotkeyError.unavailable }
        guard shortcut.valid else { throw GlobalHotkeyError.invalid }
        guard !conflicts(shortcut) else { throw GlobalHotkeyError.conflict }
        // 先落盘，后替换系统注册和偏好。已关闭窗口的绑定自带重开快照。
        if checkpoint, !persistIdentity(id) { throw GlobalHotkeyError.unavailable }
        try registry.bind(shortcut.chord, to: .workspace(id))
    }

    /// 系统冲突不删除已保存的偏好；设置页展示错误，可以重新录制或清除。
    func restore(_ data: Data?) {
        for id in saved.keys { registry.remove(.workspace(id)) }
        saved = data.flatMap { try? PropertyListDecoder().decode([UUID: Saved].self, from: $0) } ?? [:]
        var invalid = ambiguousIDs
        for (id, record) in saved {
            if record.ambiguous == true || record.pane.tab.workspaceID.map({ $0 != id }) == true {
                invalid.insert(id)
            }
        }
        rejectAmbiguousIDs(invalid)
        revalidate()
    }

    /// KeyBindings.rebuildMenus 后调用。应用内快捷键优先，冲突解除后重新启用。
    func revalidate() {
        failures.removeAll()
        for (id, record) in saved {
            do { try register(record.shortcut, for: id) }
            catch {
                registry.remove(.workspace(id))
                failures[id] = error as? GlobalHotkeyError ?? .unavailable
            }
        }
        settings?.refresh()
    }

    func set(_ shortcut: WorkspaceHotkey, for id: UUID) throws {
        sync()
        guard !isAmbiguous(id) else { throw GlobalHotkeyError.unavailable }
        let live = uniqueTargets[id]
        guard let pane = live?.pane ?? saved[id]?.pane else {
            throw GlobalHotkeyError.unavailable
        }
        guard !saved.contains(where: { $0.key != id && $0.value.shortcut.chord == shortcut.chord }) else {
            throw GlobalHotkeyError.conflict
        }
        try register(shortcut, for: id, checkpoint: live != nil)
        saved[id] = Saved(shortcut: shortcut, pane: pane)
        failures[id] = nil
        persist()
    }

    func clear(_ id: UUID) {
        registry.remove(.workspace(id))
        failures[id] = nil
        if saved.removeValue(forKey: id) != nil { persist() }
    }

    func update(_ live: [WorkspaceHotkeyTarget], owners: Set<ObjectIdentifier>) {
        guard targets != live else { return }
        let previous = uniqueTargets
        targets = live
        var byID: [UUID: WorkspaceHotkeyTarget] = [:]
        var duplicates = Set<UUID>()
        for target in live where !isAmbiguous(target.id) {
            if target.pane.tab.workspaceID.map({ $0 != target.id }) == true ||
                byID.updateValue(target, forKey: target.id) != nil {
                duplicates.insert(target.id)
            }
        }
        uniqueTargets = byID
        rejectAmbiguousIDs(duplicates)
        var changed = false
        for id in saved.keys where !isAmbiguous(id) {
            if let target = uniqueTargets[id] {
                if saved[id]?.pane != target.pane {
                    saved[id]?.pane = target.pane
                    changed = true
                }
            } else if let old = previous[id], owners.contains(old.owner) {
                // 拥有者仍在而标签消失，说明是删除、批量关闭或被标签上限挤掉。
                registry.remove(.workspace(id))
                failures[id] = nil
                saved[id] = nil
                changed = true
            }
        }
        if changed { persist() }
        settings?.refresh()
    }

    func destination(for id: UUID) -> Destination? {
        guard !isAmbiguous(id), let record = saved[id], failures[id] == nil else { return nil }
        if let target = uniqueTargets[id] { return .live(target) }
        var pane = record.pane
        pane.tab.workspaceID = id
        return .reopen(pane)
    }

    /// 会话恢复早于系统热键注册。窗口刚恢复时也要识别旧偏好中的引用。
    func references(_ id: UUID) -> Bool {
        if idPath != nil || !saved.isEmpty { return saved[id] != nil }
        guard let data = Preferences.workspaceHotkeysData else { return false }
        return (try? PropertyListDecoder().decode([UUID: Saved].self, from: data))?[id] != nil
    }

    // MARK: 会话恢复完成后启动；调用方给出 AppDelegate 的存活窗口台账，绝不依赖 isVisible。

    /// 会话里的 ID 必须来自 WorkspaceManager.Entry，syncActive 保留、复制新建、恢复时从快照读回。
    /// 仅在快照中携带 ID，不能改变活动窗格用来判定是否重建视图的 SessionPane 相等性。
    func start(id: KeyPath<SessionTab, UUID?>, windows: @escaping () -> [MainWindowController]) {
        guard ProcessInfo.processInfo.environment["NSPACE_UITEST"] == nil else { return }
        idPath = id
        self.windows = windows
        restore(Preferences.workspaceHotkeysData)
        sync()
    }

    /// noteStateChanged 可传入刚生成的快照，避免再次同步窗格。无绑定、设置页未打开时不做额外工作。
    func sync(_ snapshots: [SessionWorkspaces]? = nil) {
        guard let idPath, !saved.isEmpty || settings != nil else { return }
        let controllers = windows().filter { $0.window != nil }
        var live: [WorkspaceHotkeyTarget] = []
        for (w, wc) in controllers.enumerated() {
            let snapshot = if let snapshots, snapshots.count == controllers.count { snapshots[w] }
                           else { wc.workspaceSnapshot() }
            live += WorkspaceHotkeyTarget.collect(snapshot, owner: ObjectIdentifier(wc), windowIndex: w) {
                $0[keyPath: idPath]
            }
        }
        update(live, owners: Set(controllers.map(ObjectIdentifier.init)))
    }

    /// 先验证，再展开窗格或切换标签。离线时不能走普通标签恢复的个人目录回退。
    func checkedDestination(for id: UUID) throws -> Destination? {
        sync()
        guard let destination = destination(for: id) else { return nil }
        let path = destination.pane.tab.path
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue, FileManager.default.isReadableFile(atPath: path),
              FileManager.default.isExecutableFile(atPath: path) else { throw CocoaError(.fileReadNoSuchFile) }
        return destination
    }

    func activate(_ id: UUID) {
        let destination: Destination
        do {
            guard let checked = try checkedDestination(for: id) else { return }
            destination = checked
        } catch {
            NSApp.unhide(nil)
            NSApp.activate()
            let message = L10n.t("settings.workspaceHotkey.missing")
            if let window = (NSApp.delegate as? AppDelegate)?.frontmostMainWindow {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
                Toast.show(message, in: window)
            } else {
                let alert = NSAlert()
                alert.messageText = message
                alert.runModal()
            }
            return
        }
        NSApp.unhide(nil)
        NSApp.activate()
        let wc: MainWindowController
        switch destination {
        case .live(let target):
            guard let owner = windows().first(where: { ObjectIdentifier($0) == target.owner }) else { return }
            wc = owner
            let layout = target.revealingLayout(from: wc.grid.layout)
            if layout != wc.grid.layout {
                wc.grid.apply(layout: layout)
                wc.deck.syncLayout(layout)
            }
            wc.grid.setActivePane(target.paneIndex)
            let tabs = wc.workspaces.snapshot.tabs
            guard tabs.indices.contains(target.tabIndex), tabs[target.tabIndex].tab.workspaceID == id,
                  !isAmbiguous(id) else { return }
            wc.switchWorkspace(to: target.tabIndex)
            wc.grid.activePane.retryOfflineWorkspace()
        case .reopen(let pane):
            guard let delegate = NSApp.delegate as? AppDelegate else { return }
            let directory = URL(fileURLWithPath: pane.tab.path, isDirectory: true)
            wc = delegate.openWindow(at: directory, orderFront: false)
            let window = SessionWindow(layoutRaw: PaneLayout.single.rawValue, panes: [pane], activePaneIndex: 0)
            wc.restoreWorkspaces(SessionWorkspaces(workspaces: [window], activeWorkspace: 0, secondaryPaneTabs: []))
            delegate.noteStateChanged()
        }
        if wc.window?.isMiniaturized == true { wc.window?.deminiaturize(nil) }
        wc.window?.makeKeyAndOrderFront(nil)
        wc.grid.activePane.focusFileView()
    }
}
