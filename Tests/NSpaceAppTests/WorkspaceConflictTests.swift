import AppKit
import SessionStore
import Testing
@testable import NSpaceApp

@MainActor
@Suite(.serialized)
struct WorkspaceConflictTests {
    @MainActor
    private final class KeySink: NSObject {
        var hits: [String] = []
        @objc func receive(_ item: NSMenuItem) { hits.append(item.title) }
    }

    /// 用主菜单装配后的实际 keyEquivalent 模拟按键，只把操作送到本地接收器。
    @Test func legacyOverridesWinAndDefaultLabelsRecoverWithoutRecreatingButtons() throws {
        let app = NSApplication.shared
        let main = app.mainMenu, windows = app.windowsMenu
        let domain = "nspace-uitest-keys-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        let old = KeyBindings.defaults
        defer {
            app.mainMenu = main
            app.windowsMenu = windows
            KeyBindings.defaults = old
            defaults.removePersistentDomain(forName: domain)
        }
        KeyBindings.defaults = defaults
        let cases: [(custom: String, added: String, key: String, code: UInt16, mods: NSEvent.ModifierFlags,
                     original: Selector, new: Selector)] = [
            ("refresh", "remoteLocations", "k", 40, .command,
             #selector(FileListViewController.refresh(_:)), #selector(AppDelegate.showRemoteLocations(_:))),
            ("duplicate", "quickLaunch", "p", 35, .command,
             #selector(FileListViewController.duplicateItems(_:)), #selector(MainWindowController.showQuickLaunch(_:))),
            ("getInfo", "folderSync", "s", 1, [.command, .shift],
             #selector(FileListViewController.getInfo(_:)), #selector(MainWindowController.showFolderSync(_:))),
            ("toggleHidden", "browseArchive", "o", 31, [.command, .option],
             #selector(FileListViewController.toggleHiddenFiles(_:)), #selector(MainWindowController.browseArchive(_:)))
        ]
        for c in cases { defaults.set("\(c.mods.rawValue)|\(c.key)", forKey: "kb.\(c.custom)") }
        #expect(defaults.string(forKey: "kb.refresh") == "1048576|k")
        let buttons = cases.map { ShortcutRecorderButton(bindingID: $0.added) }
        let sink = KeySink()
        func verify(recovered: Bool) throws {
            app.mainMenu = MainMenu.build()
            for (index, c) in cases.enumerated() {
                let winner = recovered ? c.added : c.custom
                let command = try #require(MainMenu.uiTestMenuItem(for: c.original)?.item)
                let added = try #require(MainMenu.uiTestMenuItem(for: c.new)?.item)
                let expected = KeyBindings.binding(winner)
                #expect(expected.key == c.key && expected.mods == c.mods)
                #expect(defaults.object(forKey: "kb.\(c.added)") == nil)
                #expect(KeyBindings.binding(c.added).key == (recovered ? c.key : ""))
                #expect(buttons[index].title == (recovered ? KeyBindings.display(winner) : "—"))
                #expect(added.keyEquivalent.lowercased() == (recovered ? c.key : ""))
                let menu = NSMenu()
                menu.autoenablesItems = false
                for (name, actual) in [(c.custom, command), (c.added, added)] {
                    let item = menu.addItem(withTitle: name, action: #selector(KeySink.receive(_:)),
                                            keyEquivalent: actual.keyEquivalent)
                    item.keyEquivalentModifierMask = actual.keyEquivalentModifierMask
                    item.target = sink
                }
                // 让 AppKit 生成组合键的 characters 与 charactersIgnoringModifiers，绝不 post 到系统。
                let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: c.code, keyDown: true))
                key.flags = CGEventFlags(rawValue: UInt64(c.mods.rawValue))
                let event = try #require(NSEvent(cgEvent: key))
                sink.hits = []
                #expect(menu.performKeyEquivalent(with: event))
                #expect(sink.hits == [winner])
            }
        }
        try verify(recovered: false)
        KeyBindings.reset("refresh")
        KeyBindings.set("duplicate", key: "", mods: [])
        KeyBindings.set("getInfo", key: "i", mods: .command)
        KeyBindings.reset("toggleHidden")
        try verify(recovered: true)
        KeyBindings.set("quickLaunch", key: "", mods: [])
        KeyBindings.set("duplicate", key: "p", mods: .command)
        KeyBindings.reset("duplicate")
        #expect(KeyBindings.binding("quickLaunch").key.isEmpty && buttons[1].title == "—")
    }

    private func pane(_ id: UUID, _ path: String) -> SessionPane {
        var tab = SessionTab(path: path)
        tab.workspaceID = id
        return SessionPane(tab: tab)
    }

    private func window(_ left: SessionPane, _ right: SessionPane? = nil) -> SessionWorkspaces {
        let layout = right == nil ? PaneLayout.single : .dualH
        let slot = SessionWindow(layoutRaw: layout.rawValue, panes: [left] + [right].compactMap { $0 },
                                 activePaneIndex: right == nil ? 0 : 1)
        return SessionWorkspaces(workspaces: [slot], activeWorkspace: 0,
                                 secondaryPaneTabs: right.map { [SessionPaneTabs(tabs: [$0], activeIndex: 0)] })
    }

    private let shortcut = WorkspaceHotkey(mods: [.option, .control], code: 0, key: "a", display: "⌃⌥A")

    @Test func repairAcrossWindowsPanesAndLegacyColumnsNeverKeepsTheFirstDuplicate() throws {
        let both = UUID(), across = UUID(), unique = UUID()
        let left = pane(both, "/identical")
        let right = pane(both, "/identical")
        var primary = window(left, right)
        primary.secondaryPaneTabs?[0].tabs.append(pane(across, "/second"))
        let other = window(pane(across, "/third"), pane(unique, "/identical"))
        var snapshot = SessionSnapshot(windows: [primary, other])
        #expect(snapshot.workspaceIDCounts == [both: 2, across: 2, unique: 1])
        let invalid = snapshot.repairWorkspaceIDs()
        #expect(invalid == [both, across])
        let ids = snapshot.workspaceIDCounts
        #expect(ids.count == 5 && ids.values.allSatisfy { $0 == 1 })
        #expect(ids[unique] == 1 && ids[both] == nil && ids[across] == nil)
        #expect(snapshot.repairWorkspaceIDs().isEmpty)
        #expect(snapshot.windows[0].workspaces[0].activePaneIndex == 1)
        #expect(snapshot.windows[0].tabs(forPane: 1).tabs[1].tab.path == "/second")
        let restored = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(restored.workspaceIDCounts == ids)
        let owner = NSObject()
        let targets = WorkspaceHotkeyTarget.collect(restored.windows[0], owner: ObjectIdentifier(owner),
                                                   windowIndex: 0, identity: \.workspaceID)
        let rightID = try #require(restored.windows[0].tabs(forPane: 1).tabs[0].tab.workspaceID)
        let registry = GlobalHotkeyRegistry { _, _ in {} }
        let hotkeys = WorkspaceHotkeys(registry: registry, conflicts: { _ in false }, save: { _ in })
        hotkeys.rejectAmbiguousIDs(invalid)
        hotkeys.update(targets, owners: [ObjectIdentifier(owner)])
        try hotkeys.set(shortcut, for: rightID)
        #expect(registry.action(for: 1) == .workspace(rightID))
        guard case .live(let selected) = hotkeys.destination(for: rightID) else {
            Issue.record("Repaired right pane is unreachable")
            return
        }
        #expect(selected.paneIndex == 1 && selected.tabIndex == 0)
        #expect(hotkeys.destination(for: both) == nil)

        var legacy = primary
        legacy.secondaryPaneTabs = nil
        var old = SessionSnapshot(windows: [legacy])
        #expect(old.repairWorkspaceIDs() == [both])
        #expect(old.workspaceIDCounts.count == 2 && old.workspaceIDCounts[both] == nil)
        let group = try #require(WorkspaceManager(restoring: .init(tabs: [left, right], activeIndex: 1)))
        let repaired = Set(group.snapshot.tabs.compactMap(\.tab.workspaceID))
        #expect(!repaired.contains(both) && repaired.count == 2)
        group.duplicate(at: 0, limit: 0)
        #expect(!repaired.contains(group.activeID))
    }

    @Test(arguments: [false, true])
    func ambiguousHotkeysNeverReassignOrReopen(acrossWindows: Bool) throws {
        let id = UUID(), good = UUID()
        let left = pane(id, "/left"), right = pane(id, "/right")
        let owner = NSObject(), other = NSObject()
        let first = ObjectIdentifier(owner), second = acrossWindows ? ObjectIdentifier(other) : first
        let a = WorkspaceHotkeyTarget(id: id, owner: first, windowIndex: 0, paneIndex: 0, tabIndex: 0, pane: left)
        let b = WorkspaceHotkeyTarget(id: id, owner: second, windowIndex: acrossWindows ? 1 : 0,
                                     paneIndex: acrossWindows ? 0 : 1, tabIndex: 0, pane: right)
        let c = WorkspaceHotkeyTarget(id: good, owner: first, windowIndex: 0, paneIndex: 0,
                                     tabIndex: 1, pane: pane(good, "/right"))
        var data: Data?
        var registered = 0
        let registry = GlobalHotkeyRegistry { _, _ in registered += 1; return {} }
        let hotkeys = WorkspaceHotkeys(registry: registry, conflicts: { _ in false }, save: { data = $0 })
        hotkeys.update([b], owners: [second])
        try hotkeys.set(shortcut, for: id)
        let original = try #require(data)
        hotkeys.update([a, b, c], owners: [first, second])
        #expect(hotkeys.destination(for: id) == nil && registry.action(for: 1) == nil)
        #expect(throws: GlobalHotkeyError.unavailable) { try hotkeys.set(shortcut, for: id) }
        #expect(hotkeys.closed.first?.path == "/right")
        hotkeys.update([a, c], owners: [first])
        hotkeys.revalidate()
        #expect(hotkeys.destination(for: id) == nil && registered == 1)
        let next = WorkspaceHotkeys(registry: registry, conflicts: { _ in false }, save: { _ in })
        next.restore(data)
        #expect(next.destination(for: id) == nil && registered == 1)
        let startup = WorkspaceHotkeys(registry: registry, conflicts: { _ in false }, save: { _ in })
        startup.rejectAmbiguousIDs([id])
        startup.restore(original)
        #expect(startup.destination(for: id) == nil && registered == 1)
        hotkeys.clear(id)
        try hotkeys.set(shortcut, for: good)
        #expect(hotkeys.destination(for: good) == .live(c) && registered == 2)
        withExtendedLifetime((owner, other)) {}
    }

    @Test func ambiguousReferencesFailBeforeSessionOrQuickLaunchWrites() async throws {
        let root = URL.temporaryDirectory.appending(path: "nspace-uitest-a06-identity-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root)
        let writer = WorkspaceSessionPersistence(store: store)
        let id = UUID()
        let left = pane(id, root.path), right = pane(id, root.path)
        let item = try #require(QuickLaunchItem(kind: .workspace, path: root.path, workspaceID: id))
        let same = SessionSnapshot(windows: [window(left, right)])
        let across = SessionSnapshot(windows: [window(left), window(right)])
        var writes = 0
        for snapshot in [same, across] {
            #expect(!writer.checkpoint(snapshot, referencing: [id]))
            #expect(throws: CocoaError.self) {
                try MainWindowController.saveQuickLaunch([item.record], replacing: [],
                    checkpoint: { writer.checkpoint(snapshot, referencing: $0) }, save: { _ in writes += 1 })
            }
            var previous = item.record
            previous["path"] = root.path + "/old"
            #expect(throws: CocoaError.self) {
                try MainWindowController.saveQuickLaunch([item.record], replacing: [previous],
                    checkpoint: { writer.checkpoint(snapshot, referencing: $0) }, save: { _ in writes += 1 })
            }
        }
        #expect(writes == 0)
        #expect(await store.load() == nil)
        var repaired = across
        _ = repaired.repairWorkspaceIDs()
        let new = try #require(repaired.windows[1].tabs(forPane: 0).tabs[0].tab.workspaceID)
        let current = try #require(QuickLaunchItem(kind: .workspace, path: root.path, workspaceID: new))
        var switched: [Int] = []
        let actions = QuickLaunchActions(workspaces: { [(new, root.path)] },
                                         switchWorkspace: { switched.append($0); return true },
                                         navigate: { _ in false }, open: { _ in false })
        await #expect(throws: QuickLaunchError.workspaceUnavailable) { try await actions.launch(item) }
        #expect(switched.isEmpty)
        #expect(throws: CocoaError.self) {
            try MainWindowController.saveQuickLaunch([current.record, current.record], replacing: [],
                                                     checkpoint: { _ in true }, save: { _ in writes += 1 })
        }
        #expect(throws: CocoaError.self) {
            try MainWindowController.saveQuickLaunch([current.record], replacing: [],
                checkpoint: { writer.checkpoint(repaired, referencing: $0) },
                save: { _ in throw CocoaError(.fileWriteOutOfSpace) })
        }
        #expect(await store.load() == repaired && writes == 0)
    }
}
