import AppKit
import SessionStore
import Testing
@testable import NSpaceApp

/// 使用真实面板、表格、菜单和键盘事件。窗口始终不可见，打开和偏好读写仅经注入回调。
@MainActor
@Suite(.serialized)
struct QuickLaunchRegressionTests {
    @MainActor
    private final class Fixture {
        let root: URL
        let panel: QuickLaunchPanelController
        let search: NSSearchField
        let table: NSTableView
        let menu: NSMenu
        let remove: NSButton
        let down: NSButton
        let status: NSTextField
        var tabs: [(id: UUID?, path: String)] = []
        var otherIDs = Set<UUID>()
        var stored: [[String: String]] = []
        var attempts = 0
        var saveError: Error?
        var skipWrite = false
        var checkpoint: (Set<UUID>) -> Bool = { _ in true }
        var opened: [URL] = []
        var navigated: [URL] = []
        var switched: [Int] = []
        var titleAtSwitch: String?
        var onRead: (() -> Void)?
        var succeed = false

        init() throws {
            _ = NSApplication.shared
            let controller = QuickLaunchPanelController()
            panel = controller
            let content = try #require(controller.window.contentView)
            content.layoutSubtreeIfNeeded()
            search = try #require(content.subviews.compactMap { $0 as? NSSearchField }.first)
            let scroll = try #require(content.subviews.compactMap { $0 as? NSScrollView }.first)
            table = try #require(scroll.documentView as? NSTableView)
            let bar = try #require(content.subviews.compactMap { $0 as? NSStackView }.first)
            let add = try #require(bar.arrangedSubviews.first as? NSPopUpButton)
            menu = try #require(add.menu)
            remove = try #require(bar.arrangedSubviews[1] as? NSButton)
            down = try #require(bar.arrangedSubviews[3] as? NSButton)
            status = try #require(bar.arrangedSubviews[4] as? NSTextField)
            root = URL.temporaryDirectory.appending(path: "nspace-uitest-launch-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }

        func close() {
            #expect(!panel.window.isVisible)
            panel.window.close()
            try? FileManager.default.removeItem(at: root)
        }

        func file(_ name: String, text: String = "document") throws -> URL {
            let url = root.appending(path: name, directoryHint: .notDirectory)
            try Data(text.utf8).write(to: url)
            return url
        }

        func directory(_ name: String) throws -> URL {
            let url = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func configure() {
            var actions = QuickLaunchActions(workspaces: { [unowned self] in
                onRead?()
                return tabs
            }, switchWorkspace: { [unowned self] index in
                titleAtSwitch = selected(0)
                switched.append(index)
                return succeed
            }, navigate: { [unowned self] url in
                navigated.append(url)
                return succeed
            }, open: { [unowned self] url in
                opened.append(url)
                return succeed
            })
            actions.otherWorkspaceIDs = { [unowned self] in otherIDs }
            panel.configure(records: stored, actions: actions, readBack: { [unowned self] in stored }) {
                [unowned self] proposed in
                attempts += 1
                if let saveError { throw saveError }
                if skipWrite { return }
                try MainWindowController.saveQuickLaunch(proposed, replacing: stored,
                                                         checkpoint: checkpoint, save: { stored = $0 })
            }
            #expect(panel.window.makeFirstResponder(search))
        }

        func selected(_ column: Int) -> String? {
            let cell = panel.tableView(table, viewFor: table.tableColumns[column], row: table.selectedRow)
            return (cell as? NSTableCellView)?.textField?.stringValue
        }

        func filter(_ query: String) {
            search.stringValue = query
            panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        }

        func key(_ code: UInt16) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.window.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            panel.window.sendEvent(event)
        }

        func enter() async throws {
            try key(36)
            await panel.task?.value
        }

        func addWorkspace(_ id: UUID) async throws {
            panel.menuNeedsUpdate(menu)
            let row = try #require(menu.items.firstIndex { ($0.representedObject as? QuickLaunchItem)?.workspaceID == id })
            menu.performActionForItem(at: row)
            await panel.task?.value
        }
    }

    @Test func redirectedAncestorsNeverReachCallbacks() async throws {
        let f = try Fixture()
        defer { f.close() }
        let fm = FileManager.default
        let original = try f.directory("Original")
        let other = try f.directory("Other")
        let file = try f.file("Original/Note.txt")
        let folder = try f.directory("Original/Folder")
        let app = try f.directory("Original/Test.app")
        _ = try f.file("Other/Note.txt")
        _ = try f.directory("Other/Folder")
        _ = try f.directory("Other/Test.app")
        let id = UUID()
        f.tabs = [(id, folder.path)]
        f.configure()
        f.panel.addURLs([file, folder, app])
        await f.panel.task?.value
        try await f.addWorkspace(id)
        #expect(f.stored.compactMap { $0["kind"] } == ["file", "folder", "application", "workspace"])
        try fm.moveItem(at: original, to: f.root.appending(path: "Moved"))
        try fm.createSymbolicLink(at: original, withDestinationURL: other)
        f.configure()
        for row in 0..<4 {
            f.table.selectRowIndexes([row], byExtendingSelection: false)
            try await f.enter()
            #expect(f.status.stringValue == L10n.t("quickLaunch.unsupported"))
        }
        #expect(f.opened.isEmpty && f.navigated.isEmpty && f.switched.isEmpty)
        let saved = f.stored
        f.stored = []
        f.configure()
        f.panel.addURLs([file, folder, app])
        await f.panel.task?.value
        try await f.addWorkspace(id)
        #expect(f.stored.isEmpty && f.table.numberOfRows == 0)
        #expect(f.status.stringValue == L10n.t("quickLaunch.unsupported"))
        try fm.removeItem(at: original)
        try fm.moveItem(at: f.root.appending(path: "Moved"), to: original)
        f.stored = saved
        f.configure()
        try await f.enter()
        #expect(f.opened.map(\.path) == [file.path])
    }

    @Test func systemAliasPathsKeepOriginalSpellingAndUnknownDocuments() async throws {
        let f = try Fixture()
        defer { f.close() }
        let doc = try f.file("Café #1 %2F?.nspacecustom")
        let real = doc.resolvingSymlinksInPath()
        var paths = Set([doc.path, real.path])
        if real.path.hasPrefix("/private/var/") || real.path.hasPrefix("/private/tmp/") {
            paths.insert(String(real.path.dropFirst("/private".count)))
        }
        for path in paths {
            let url = URL(filePath: path, directoryHint: .notDirectory)
            let item = try await QuickLaunchItem.inspect(url)
            #expect(item.path == path && item.kind == .file)
            f.stored = [item.record]
            f.configure()
            #expect(f.selected(1) == path)
            try await f.enter()
            #expect(f.opened.last?.path == path)
            #expect(f.opened.last?.resolvingSymlinksInPath().path == real.path)
        }
    }

    @Test func noTypeInformationDoesNotAdmitScriptsOrDropDocuments() async throws {
        let f = try Fixture()
        defer { f.close() }
        let extensions = ["PY", "applescript", "rb", "pl", "JS", "ps1", "php", "zsh", "scptd"]
        var rejected = [URL]()
        for ext in extensions {
            #expect(QuickLaunchItem.isRunnable(extension: ext, contentType: nil))
            rejected.append(try f.file("script." + ext))
        }
        rejected.append(try f.file("no-extension", text: "#!/bin/sh\n# fixture"))
        let doc = try f.file("Notes.txt")
        let folder = try f.directory("folder.py")
        f.configure()
        f.panel.addURLs([doc, folder] + rejected)
        await f.panel.task?.value
        #expect(f.stored.compactMap { $0["path"] } == [doc.path, folder.path])
        #expect(f.status.stringValue == L10n.t("quickLaunch.unsupported"))
        f.stored += rejected.map { ["kind": "file", "path": $0.path] }
        f.configure()
        for row in 2..<f.stored.count {
            f.table.selectRowIndexes([row], byExtendingSelection: false)
            try await f.enter()
            #expect(f.status.stringValue == L10n.t("quickLaunch.unsupported"))
        }
        #expect(f.opened.isEmpty)
        f.filter("Notes")
        try await f.enter()
        f.filter("folder.py")
        try await f.enter()
        #expect(f.opened.map(\.path) == [doc.path])
        #expect(f.navigated.map(\.path) == [folder.path])
    }

    @Test func identitySurvivesRefreshReorderingAndReopening() async throws {
        let f = try Fixture()
        defer { f.close() }
        let old = try f.directory("A07-Old")
        let new = try f.directory("New")
        let doc = try f.file("A07-Old.txt")
        let manager = WorkspaceManager(initial: SessionPane(tab: SessionTab(path: old.path)))
        manager.duplicate(at: 0, limit: 0)
        let id = manager.activeID
        f.onRead = { [unowned f] in f.tabs = manager.snapshot.tabs.map { ($0.tab.workspaceID, $0.tab.path) } }
        f.stored = [["kind": "file", "path": doc.path]]
        f.configure()
        try await f.addWorkspace(id)
        #expect(f.selected(0) == "2. A07-Old")
        manager.syncActive(SessionPane(tab: SessionTab(path: new.path)), history: ([], []))
        f.panel.menuNeedsUpdate(f.menu)
        #expect(f.selected(0) == "2. New" && f.selected(1) == new.path)
        try await f.enter()
        #expect(f.switched == [1] && f.opened.isEmpty)
        #expect(manager.close(at: 1))
        manager.duplicate(at: 0, limit: 0)
        try await f.enter()
        #expect(f.switched == [1] && f.status.stringValue == L10n.t("quickLaunch.workspaceUnavailable"))
        #expect(manager.reopenLastClosed(limit: 0))
        try await f.enter()
        #expect(f.switched == [1, 2] && f.titleAtSwitch == "3. New")
        #expect(manager.snapshot.tabs[2].tab.workspaceID == id)
        #expect(f.attempts == 1)
        manager.syncActive(SessionPane(tab: SessionTab(path: old.path)), history: ([], []))
        f.panel.menuNeedsUpdate(f.menu)
        f.filter("A07-Old")
        try f.key(125)
        #expect(f.selected(1) == old.path)
        manager.syncActive(SessionPane(tab: SessionTab(path: new.path)), history: ([], []))
        f.panel.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: f.panel.window))
        #expect(f.table.numberOfRows == 1)
        #expect(f.table.selectedRow == -1)
        try await f.enter()
        #expect(f.opened.isEmpty)
    }

    @Test func identityAndNumberRecheckedAfterIO() async throws {
        let f = try Fixture()
        defer { f.close() }
        let a = try f.directory("A"), b = try f.directory("B")
        let id = UUID(), other = UUID()
        f.tabs = [(id, a.path), (other, b.path)]
        let item = try #require(QuickLaunchItem(kind: .workspace, path: a.path, workspaceID: id))
        f.stored = [item.record]
        f.configure()
        var reads = 0
        f.onRead = { [unowned f] in
            guard f.panel.task != nil else { return }
            reads += 1
            if reads == 2 { f.tabs.reverse() }
        }
        try await f.enter()
        #expect(f.titleAtSwitch == "2. A" && f.switched == [1])
        f.onRead = nil
        f.tabs = [(id, a.path), (id, b.path)]
        f.panel.menuNeedsUpdate(f.menu)
        #expect(!f.menu.items.contains { $0.representedObject is QuickLaunchItem })
        #expect(f.selected(1) == a.path)
        try await f.enter()
        #expect(f.status.stringValue == L10n.t("quickLaunch.workspaceUnavailable"))
        var right = SessionTab(path: b.path)
        right.workspaceID = id
        let secondary = SessionPaneTabs(tabs: [SessionPane(tab: right)], activeIndex: 0)
        let snapshot = SessionWorkspaces(workspaces: [], activeWorkspace: 0, secondaryPaneTabs: [secondary])
        f.otherIDs = QuickLaunchActions.workspaceIDs(in: snapshot, excludingPane: 0)
        f.tabs = [(id, a.path)]
        try await f.enter()
        #expect(f.switched == [1] && f.attempts == 0)
        #expect(f.status.stringValue == L10n.t("quickLaunch.workspaceUnavailable"))
        f.otherIDs = []
        f.tabs = [(id, b.path)]
        try await f.enter()
        #expect(f.switched == [1] && f.selected(1) == b.path)
        try await f.enter()
        #expect(f.switched == [1, 0] && f.titleAtSwitch == "1. B")
    }

    @Test func selectionAndFilterCancelOnlyThePendingLaunch() async throws {
        let f = try Fixture()
        defer { f.close() }
        let a = try f.file("Alpha.txt"), b = try f.file("Beta.txt")
        f.configure()
        f.panel.addURLs([a, b])
        await f.panel.task?.value
        try f.key(36)
        let pending = try #require(f.panel.task)
        f.filter("Beta")
        await pending.value
        #expect(pending.isCancelled && f.opened.isEmpty)
        #expect(f.selected(1) == b.path && f.status.stringValue == L10n.t("quickLaunch.hint"))
        f.filter("")
        try f.key(36)
        let mouse = try #require(f.panel.task)
        f.table.selectRowIndexes([1], byExtendingSelection: false)
        await mouse.value
        #expect(mouse.isCancelled && f.opened.isEmpty)
        try f.key(126)
        f.succeed = true
        try f.key(36)
        let first = try #require(f.panel.task)
        try f.key(125)
        #expect(f.selected(1) == b.path)
        try await f.enter()
        await first.value
        #expect(first.isCancelled && f.opened.map(\.path) == [b.path])
        #expect(f.attempts == 1)
    }

    @Test func failedSessionCheckpointDoesNotBlockOrdinaryFile() async throws {
        let f = try Fixture()
        defer { f.close() }
        let blocked = try f.file("not-a-directory")
        let writer = WorkspaceSessionPersistence(store: SessionStore(directory: blocked))
        let manager = WorkspaceManager(initial: SessionPane(tab: SessionTab(path: f.root.path)))
        let window = SessionWindow(layoutRaw: 1, panes: manager.snapshot.tabs, activePaneIndex: 0)
        let snapshot = SessionSnapshot(windows: [SessionWorkspaces(workspaces: [window], activeWorkspace: 0)])
        var checkpoints = 0
        f.checkpoint = { ids in
            checkpoints += 1
            return writer.checkpoint(snapshot, referencing: ids)
        }
        f.tabs = [(manager.activeID, f.root.path)]
        f.configure()
        try await f.addWorkspace(manager.activeID)
        #expect(f.stored.isEmpty && f.table.numberOfRows == 0)
        #expect(f.status.stringValue == CocoaError(.fileWriteUnknown).localizedDescription)
        let file = try f.file("safe.txt")
        f.panel.addURLs([file])
        await f.panel.task?.value
        #expect(checkpoints == 1 && f.stored.compactMap { $0["path"] } == [file.path])
        f.configure()
        try await f.enter()
        #expect(f.opened.map(\.path) == [file.path])
    }

    @Test func rejectedSavePreservesSelectionAndNextEdit() async throws {
        let f = try Fixture()
        defer { f.close() }
        let doc = try f.file("First.txt"), next = try f.file("Next.txt")
        let id = UUID()
        f.tabs = [(id, f.root.path)]
        f.stored = [["kind": "file", "path": doc.path]]
        f.configure()
        f.filter("First")
        // 旧入口仅提前返回。回读的偏好没有变化，应撤销此次编辑。
        f.skipWrite = true
        try await f.addWorkspace(id)
        #expect(f.table.numberOfRows == 1 && f.selected(1) == doc.path)
        #expect(f.search.stringValue == "First" && f.remove.isEnabled)
        #expect(f.status.stringValue == CocoaError(.fileWriteUnknown).localizedDescription)
        f.skipWrite = false
        f.panel.addURLs([next])
        await f.panel.task?.value
        #expect(f.stored.compactMap { $0["path"] } == [doc.path, next.path])
        // 新入口直接抛出保存错误。混合添加的无效项不能覆盖保存错误。
        let error = CocoaError(.fileWriteOutOfSpace)
        f.saveError = error
        try f.key(126)
        f.down.performClick(nil)
        #expect(f.selected(1) == doc.path && f.table.selectedRow == 0)
        #expect(f.status.stringValue == error.localizedDescription)
        f.filter("Next")
        f.remove.performClick(nil)
        #expect(f.selected(1) == next.path && f.status.stringValue == error.localizedDescription)
        f.panel.addURLs([try f.file("Rejected.txt"), try f.file("NotAllowed.command")])
        await f.panel.task?.value
        #expect(f.search.stringValue == "Next" && f.selected(1) == next.path)
        #expect(f.status.toolTip == error.localizedDescription)
        f.saveError = nil
        f.remove.performClick(nil)
        #expect(f.stored.compactMap { $0["path"] } == [doc.path])
        try await f.addWorkspace(id)
        #expect(f.stored.compactMap { $0["path"] } == [doc.path, f.root.path])
        #expect(f.selected(1) == f.root.path && f.search.stringValue.isEmpty)
        #expect(f.attempts == 7)
        f.configure()
        #expect(f.table.numberOfRows == 2)
    }
}
