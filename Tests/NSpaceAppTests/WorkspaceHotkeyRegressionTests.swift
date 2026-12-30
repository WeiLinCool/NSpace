import AppKit
import SessionStore
import Testing
@testable import NSpaceApp

/// 不启动应用，不安装 Carbon handler。窗口只作为控件的宿主，持久化写入独立目录。
@MainActor
@Suite(.serialized)
struct WorkspaceHotkeyRegressionTests {
    private let shortcut = WorkspaceHotkey(mods: [.control, .option], code: 0, key: "a", display: "⌃⌥A")

    private func fixture() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "nspace-uitest-workspace-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func single(_ pane: SessionPane) -> SessionWorkspaces {
        let window = SessionWindow(layoutRaw: PaneLayout.single.rawValue, panes: [pane], activePaneIndex: 0)
        return SessionWorkspaces(workspaces: [window], activeWorkspace: 0, secondaryPaneTabs: [])
    }

    @Test func legacyIdentityIsOnDiskBeforeQuickLaunchCanReferenceIt() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root)
        let writer = WorkspaceSessionPersistence(store: store)
        let old = single(SessionPane(tab: SessionTab(path: root.path)))
        await store.save(SessionSnapshot(windows: [old]))
        await store.flush()
        let disk = try #require(await store.load())
        let manager = try #require(WorkspaceManager(restoring: disk.windows[0].tabs(forPane: 0)))
        let id = manager.activeID
        let item = try #require(QuickLaunchItem(kind: .workspace, path: root.path, workspaceID: id))
        let ids = MainWindowController.workspaceIDs(in: [item.record, ["kind": "folder", "path": root.path]])
        #expect(ids == [id])
        // 旧的防抖请求不能晚于新 UUID 落盘；关闭最后窗口后退出只会 flush 空窗口列表。
        writer.save(disk)
        let latest = SessionSnapshot(windows: [single(manager.snapshot.tabs[0])])
        var preferences: [[String: String]] = []
        #expect(throws: CocoaError.self) {
            try MainWindowController.saveQuickLaunch([item.record], replacing: [], checkpoint: { _ in false },
                                                     save: { preferences = $0 })
        }
        #expect(preferences.isEmpty)
        try MainWindowController.saveQuickLaunch([item.record], replacing: preferences, checkpoint: { ids in
            writer.checkpoint(latest, referencing: ids)
        }, save: { preferences = $0 })
        #expect(preferences == [item.record])
        #expect(await store.load() == latest)
        #expect(writer.flush(SessionSnapshot(windows: [])))
        let reloaded = try #require(await SessionStore(directory: root).load())
        let next = try #require(WorkspaceManager(restoring: reloaded.windows[0].tabs(forPane: 0)))
        var selected: [Int] = []
        let actions = QuickLaunchActions(workspaces: { [(next.activeID, next.activeState.tab.path)] },
                                         switchWorkspace: { selected.append($0); return true },
                                         navigate: { _ in false }, open: { _ in false })
        let list = QuickLaunchList(records: preferences, workspaces: actions.availableWorkspaces())
        try await actions.launch(try #require(list.items.first))
        #expect(selected == [0])
        #expect(!writer.checkpoint(latest, referencing: [UUID()]))
        try MainWindowController.saveQuickLaunch([], replacing: preferences, checkpoint: { _ in false },
                                                 save: { preferences = $0 })
        #expect(preferences.isEmpty)
    }

    @Test func checkpointHandlesCollapsedTabsAndWriteFailureBeforeRebinding() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = WorkspaceManager(initial: SessionPane(tab: SessionTab(path: root.path)))
        let id = manager.activeID
        var window = single(manager.activeState)
        window.secondaryPaneTabs = [manager.snapshot]
        let snapshot = SessionSnapshot(windows: [window])
        let good = WorkspaceSessionPersistence(store: SessionStore(directory: root))
        let file = root.appending(path: "not-a-directory")
        try Data().write(to: file)
        let bad = WorkspaceSessionPersistence(store: SessionStore(directory: file))
        var writers = [good, bad].makeIterator()
        var steps: [String] = []
        let registry = GlobalHotkeyRegistry { _, _ in steps.append("bind"); return { steps.append("release") } }
        let hotkeys = WorkspaceHotkeys(registry: registry, conflicts: { _ in false }, persistIdentity: { id in
            steps.append("checkpoint")
            return writers.next()?.checkpoint(snapshot, referencing: [id]) == true
        }, save: { _ in steps.append("preference") })
        let owner = ObjectIdentifier(manager)
        let targets = WorkspaceHotkeyTarget.collect(window, owner: owner, windowIndex: 0, identity: \.workspaceID)
        hotkeys.update(targets, owners: [owner])
        try hotkeys.set(shortcut, for: id)
        #expect(steps == ["checkpoint", "bind", "preference"])
        let replacement = WorkspaceHotkey(mods: [.control, .option], code: 11, key: "b", display: "⌃⌥B")
        #expect(throws: GlobalHotkeyError.unavailable) { try hotkeys.set(replacement, for: id) }
        #expect(steps == ["checkpoint", "bind", "preference", "checkpoint"])
        #expect(registry.action(for: 1) == .workspace(id))
        #expect(hotkeys.shortcut(for: id) == shortcut)
    }

    @Test func finalGridSnapshotKeepsPreviouslyUnreportedViewAndHiddenState() throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let grid = PaneGridController(initialDirectory: root)
        _ = grid.view
        grid.apply(layout: .dualH)
        defer { grid.visiblePanes.forEach { $0.activeTab.model.stopWatching() } }
        let pane = grid.visiblePanes[1]
        pane.setViewMode(.list)
        pane.uiTestSetIncludeHidden(false)
        let owner = ObjectIdentifier(grid)
        let registry = GlobalHotkeyRegistry { _, _ in {} }
        var data: Data?
        let hotkeys = WorkspaceHotkeys(registry: registry, conflicts: { _ in false }, save: { data = $0 })
        func capture() {
            let live = WorkspaceHotkeyTarget.collect(grid.workspaceSnapshot(), owner: owner, windowIndex: 0,
                                                     identity: \.workspaceID)
            hotkeys.update(live, owners: [owner])
        }
        capture()
        let id = try #require(hotkeys.targets.last?.id)
        #expect(!hotkeys.hasBinding(in: owner))
        try hotkeys.set(shortcut, for: id)
        pane.setViewMode(.columns)
        pane.uiTestSetIncludeHidden(true)
        if hotkeys.hasBinding(in: owner) { capture() }
        hotkeys.update([], owners: [])
        #expect(!hotkeys.hasBinding(in: owner))
        let persisted = try #require(data)
        hotkeys.restore(persisted)
        guard case .reopen(let saved) = hotkeys.destination(for: id) else {
            Issue.record("Closing the window lost its workspace")
            return
        }
        #expect(saved.tab.workspaceID == id)
        #expect(saved.tab.includeHidden)
        #expect(saved.tab.viewMode == PaneViewMode.columns.rawValue)
        #expect(grid.activePaneIndex == 0)
    }

    @Test func offlineTargetsDoNotMoveOrOverwriteSavedLocation() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "volume", directoryHint: .isDirectory)
        let moved = root.appending(path: "offline", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let manager = WorkspaceManager(initial: SessionPane(tab: SessionTab(path: folder.path)))
        let owner = ObjectIdentifier(manager)
        let id = manager.activeID
        let pane = manager.snapshot.tabs[0]
        let target = WorkspaceHotkeyTarget(id: id, owner: owner, windowIndex: 0, paneIndex: 2, tabIndex: 1, pane: pane)
        let registry = GlobalHotkeyRegistry { _, _ in {} }
        var data: Data?
        let hotkeys = WorkspaceHotkeys(registry: registry, conflicts: { _ in false }, save: { data = $0 })
        hotkeys.update([target], owners: [owner])
        try hotkeys.set(shortcut, for: id)
        let saved = try #require(data)
        #expect(try hotkeys.checkedDestination(for: id) == .live(target))
        try FileManager.default.moveItem(at: folder, to: moved)
        #expect(throws: CocoaError.self) { try hotkeys.checkedDestination(for: id) }
        #expect(hotkeys.targets == [target])
        hotkeys.update([], owners: [])
        #expect(throws: CocoaError.self) { try hotkeys.checkedDestination(for: id) }
        #expect(data == saved)
        hotkeys.restore(saved)
        try FileManager.default.moveItem(at: moved, to: folder)
        #expect(try hotkeys.checkedDestination(for: id) == .reopen(pane))
    }

    @Test func offlineRestorePreservesAddressUntilUserNavigates() throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let missing = root.appending(path: "volume", directoryHint: .isDirectory)
        let pane = PaneViewController(directory: root)
        defer { pane.activeTab.model.stopWatching() }
        let state = SessionPane(tab: SessionTab(path: missing.path, viewMode: PaneViewMode.list.rawValue))
        pane.restoreSession(state, workspaceID: id, isReferenced: { $0 == id })
        #expect(pane.sessionPane() == state)
        #expect(pane.activeTab.browser.current.path == missing.path)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)
        pane.activeTab.model.filterQuery = "keep-filter"
        pane.retryOfflineWorkspace()
        #expect(pane.activeTab.model.directory.path == missing.path)
        #expect(pane.activeTab.model.filterQuery == "keep-filter")
        #expect(pane.activeTab.browser.backHistory.isEmpty)
        pane.navigate(to: root)
        #expect(pane.sessionPane().tab.path == root.path)
        #expect(!pane.activeTab.needsDirectoryRetry)
    }

    @Test func bothRecordersConsumeRegisteredKeysAndModifiedDeleteKeepsOldBinding() throws {
        _ = NSApplication.shared
        let host = NSWindow(contentRect: .init(x: 0, y: 0, width: 450, height: 100),
                            styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        let registry = GlobalHotkeyRegistry { _, _ in {} }
        var data: Data?
        let hotkeys = WorkspaceHotkeys(registry: registry, conflicts: { shortcut in
            ["moveToTrash", "deleteImmediately"].contains { id in
                guard let entry = KeyBindings.entry(id) else { return false }
                return shortcut.matches(key: entry.defaultKey, mods: entry.defaultMods)
            }
        }, save: { data = $0 })
        let id = UUID(), owner = ObjectIdentifier(host)
        let target = WorkspaceHotkeyTarget(id: id, owner: owner, windowIndex: 0, paneIndex: 0, tabIndex: 0,
                                            pane: SessionPane(tab: SessionTab(path: "/fixture")))
        hotkeys.update([target], owners: [owner])
        try hotkeys.set(shortcut, for: id)
        let saved = try #require(data)
        let system = SystemHotkeyRecorderButton(forWorkspace: true, hotkeys: hotkeys)
        system.workspaceID = id
        var errors: [GlobalHotkeyError] = []
        system.onChange = { if let error = $0 { errors.append(error) } }
        let local = ShortcutRecorderButton(bindingID: "workspace1")
        let oldTitle = local.title
        host.contentView?.addSubview(system)
        host.contentView?.addSubview(local)
        defer { local.cancel(); system.cancel() }
        local.begin()
        #expect(local.isRecording)
        system.begin()
        #expect(!local.isRecording && system.isRecording)
        local.begin()
        #expect(local.isRecording && !system.isRecording)
        #expect(GlobalHotkey.routedAction(1, in: registry) == nil)
        #expect(!local.isRecording && local.title == oldTitle)
        #expect(GlobalHotkey.routedAction(1, in: registry) == .workspace(id))
        func delete(_ mods: NSEvent.ModifierFlags) throws {
            system.begin()
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods,
                timestamp: 0, windowNumber: host.windowNumber, context: nil, characters: "\u{7f}",
                charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51))
            system.receive(event)
        }
        try delete(.command)
        try delete([.option, .command])
        #expect(errors == [.conflict, .conflict])
        #expect(data == saved && registry.action(for: 1) == .workspace(id))
        local.begin()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: host)
        #expect(!local.isRecording && GlobalHotkey.recorder == nil)
        try delete([])
        #expect(data == nil && registry.action(for: 1) == nil)
    }

    @Test func menuResetAndRestartSuspendLegacyToggleWithoutForgettingIt() throws {
        let registry = GlobalHotkeyRegistry { _, _ in {} }
        let entry = try #require(KeyBindings.entry("workspace1"))
        let raw = "\(NSEvent.ModifierFlags.command.rawValue)|18|⌘1"
        let shortcut = try #require(GlobalHotkey.storedShortcut(raw))
        #expect(GlobalHotkey.apply(shortcut, to: registry, conflicts: { _ in false }))
        #expect(registry.action(for: 1) == .toggle)
        let conflict: (WorkspaceHotkey) -> Bool = { $0.matches(key: entry.defaultKey, mods: entry.defaultMods) }
        #expect(!GlobalHotkey.apply(shortcut, to: registry, conflicts: conflict))
        #expect(registry.action(for: 1) == nil)
        #expect(!GlobalHotkey.apply(GlobalHotkey.storedShortcut(raw), to: registry, conflicts: conflict))
        #expect(!registry.isRegistered(.toggle))
        #expect(GlobalHotkey.apply(shortcut, to: registry, conflicts: { _ in false }))
        #expect(registry.action(for: 2) == .toggle)
        #expect(GlobalHotkey.storedShortcut("1048576|42|⌘|")?.key == "|")
    }
}
