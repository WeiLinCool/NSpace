import AppKit
import Testing
@testable import NSpaceApp

@Suite(.serialized)
@MainActor
struct QuickLaunchTests {
    private func fixture() throws -> URL {
        let dir = URL.temporaryDirectory.appending(path: "nspace-uitest-quick-launch-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    @Test func explicitListRoundTripFilterAndRemoval() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try #require(QuickLaunchItem(kind: .file, path: root.path + "/资料/Café Notes.txt"))
        let folder = try #require(QuickLaunchItem(kind: .folder, path: root.path))
        let workspace = try #require(QuickLaunchItem(kind: .workspace, path: root.path))
        var list = QuickLaunchList(records: [
            ["kind": "command", "path": root.path], ["kind": "file", "path": "relative"],
            ["kind": "application", "path": "https://invalid.test"],
            ["kind": "folder", "path": root.path + "/../elsewhere"],
            ["kind": "workspace", "path": root.path, "workspaceID": "invalid"]
        ])
        #expect(list.items.isEmpty)
        list.add([folder, file, workspace, folder])
        list.move(folder, by: -1)
        list.move(workspace, by: -1)
        #expect(list.items == [folder, workspace, file])
        let saved = list.items.map(\.record) + [["kind": "folder", "path": root.path + "/"]]
        var loaded = QuickLaunchList(records: saved)
        #expect(loaded.matching("  ") == list.items)
        #expect(loaded.matching("资料  cafe NOT").first == file)
        #expect(loaded.matching("资料 absent").isEmpty)
        loaded.remove(try #require(loaded.matching("notes").first))
        #expect(loaded.items == [folder, workspace])
    }

    @Test func openOnlyChosenTargetsAndRejectTypeChanges() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "计划; $(text).txt")
        try Data().write(to: file)
        let app = root.appending(path: "Fixture.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        let folderItem = try await QuickLaunchItem.inspect(root)
        let fileItem = try await QuickLaunchItem.inspect(file)
        let appItem = try await QuickLaunchItem.inspect(app)
        #expect(folderItem.kind == .folder)
        #expect(fileItem.kind == .file)
        #expect(appItem.kind == .application)
        var paths: [String] = []
        var folders: [String] = []
        let actions = QuickLaunchActions(workspaces: { [] }, switchWorkspace: { _ in false },
                                         navigate: { folders.append($0.path); return true },
                                         open: { paths.append($0.path); return $0.path == app.path })
        try await actions.launch(folderItem)
        try await actions.launch(appItem)
        await #expect(throws: QuickLaunchError.openFailed) { try await actions.launch(fileItem) }
        try FileManager.default.removeItem(at: file)
        await #expect(throws: QuickLaunchError.unavailable) { try await actions.launch(fileItem) }
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await #expect(throws: QuickLaunchError.unavailable) { try await actions.launch(fileItem) }
        #expect(paths == [app.path, file.path])
        #expect(folders == [root.path])
    }

    @Test func rejectScriptsLinksAndNonFileSchemes() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = try #require(URL(string: "https://invalid.test"))
        let link = root.appending(path: "Alias.txt")
        let tool = root.appending(path: "executable")
        let command = root.appending(path: "Test.COMMAND")
        try Data().write(to: command)
        try Data().write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: command)
        for url in [remote, link, tool, command] {
            await #expect(throws: QuickLaunchError.unsupported) { try await QuickLaunchItem.inspect(url) }
        }
    }

    @Test func workspaceTracksIdentityAndNeverReusesAClosedSlot() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        var tabs: [(id: UUID?, path: String)] = [(id, root.path), (UUID(), root.path)]
        var selected: [Int] = []
        let actions = QuickLaunchActions(workspaces: { tabs },
                                         switchWorkspace: { selected.append($0); return true },
                                         navigate: { _ in false }, open: { _ in false })
        let saved = try #require(QuickLaunchItem(kind: .workspace, path: root.path + "/old", workspaceID: id))
        let list = QuickLaunchList(records: [saved.record], workspaces: actions.availableWorkspaces())
        let item = try #require(list.items.first)
        #expect(item.path == root.path)
        tabs.reverse()
        try await actions.launch(item)
        tabs.removeLast()
        await #expect(throws: QuickLaunchError.workspaceUnavailable) { try await actions.launch(item) }
        tabs = [(nil, root.path), (nil, root.path)]
        #expect(actions.availableWorkspaces().isEmpty)
        tabs.removeLast()
        let legacy = try #require(actions.availableWorkspaces()[0])
        try await actions.launch(legacy)
        #expect(selected == [1, 0])
    }

    private func send(_ code: UInt16, to window: NSWindow) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                   timestamp: 0, windowNumber: window.windowNumber,
                                                   context: nil, characters: "", charactersIgnoringModifiers: "",
                                                   isARepeat: false, keyCode: code))
        window.sendEvent(event)
    }

    /// 不显示窗口、不运行文件选择器、不调用真实的打开方法。通过真实表格、菜单与事件分发验收。
    @Test func panelKeyboardFilteringAndManagement() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appending(path: "alpha.txt")
        let b = root.appending(path: "beta.txt")
        try Data().write(to: a)
        try Data().write(to: b)
        var opened: [String] = []
        var changes: [[[String: String]]] = []
        let controller = QuickLaunchPanelController()
        let window = controller.window
        defer { window.close() }
        let actions = QuickLaunchActions(workspaces: { [(nil, root.path)] }, switchWorkspace: { _ in false },
                                         navigate: { _ in false }, open: { opened.append($0.path); return false })
        controller.configure(records: [], actions: actions) { changes.append($0) }
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        let search = try #require(content.subviews.compactMap { $0 as? NSSearchField }.first)
        let scroll = try #require(content.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try #require(scroll.documentView as? NSTableView)
        let bar = try #require(content.subviews.compactMap { $0 as? NSStackView }.first)
        let add = try #require(bar.arrangedSubviews.first as? NSPopUpButton)
        let remove = try #require(bar.arrangedSubviews[1] as? NSButton)
        let down = try #require(bar.arrangedSubviews[3] as? NSButton)
        let status = try #require(bar.arrangedSubviews[4] as? NSTextField)
        let open = try #require(bar.arrangedSubviews.last as? NSButton)
        func key(_ code: UInt16) throws { try send(code, to: window) }
        func filter(_ text: String) {
            search.stringValue = text
            controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        }
        func waitForCompletion() async throws {
            await controller.task?.value
            try #require(add.isEnabled)
        }
        #expect(scroll.frame.height > 200 && search.frame.width > 400)
        #expect(!open.isEnabled && !remove.isEnabled && add.isEnabled)
        #expect(changes.isEmpty)
        controller.addURLs([a, b, a])
        try await waitForCompletion()
        #expect(changes.count == 1)
        #expect(table.numberOfRows == 2 && table.selectedRow == 0)
        #expect(window.makeFirstResponder(search))
        try key(125)
        try key(125)
        #expect(table.selectedRow == 1)
        #expect(!down.isEnabled)
        try key(126)
        #expect(table.selectedRow == 0)
        down.performClick(nil)
        #expect(changes.last?.compactMap { $0["path"] } == [b.path, a.path])
        filter("nothing-matches")
        #expect(table.numberOfRows == 0 && !open.isEnabled && !remove.isEnabled)
        try key(36)
        filter("ALPHA")
        #expect(table.numberOfRows == 1 && table.selectedRow == 0 && !down.isEnabled)
        #expect(window.makeFirstResponder(table))
        try key(36)
        try key(36)
        try await waitForCompletion()
        #expect(opened == [a.path])
        #expect(status.stringValue == L10n.t("quickLaunch.openFailed"))
        remove.performClick(nil)
        #expect(changes.last?.compactMap { $0["path"] } == [b.path])
        #expect(FileManager.default.fileExists(atPath: a.path))
        let menu = try #require(add.menu)
        try #require(menu.delegate === controller)
        menu.delegate?.menuNeedsUpdate?(menu)
        let index = try #require(menu.items.firstIndex { $0.representedObject is QuickLaunchItem })
        menu.performActionForItem(at: index)
        try await waitForCompletion()
        #expect(changes.last?.compactMap { $0["kind"] } == ["file", "workspace"])
        #expect(search.stringValue.isEmpty)
        #expect(window.makeFirstResponder(search))
        filter("beta")
        try await confirmation("Esc closes the panel with a nonempty filter") { closed in
            let token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                               object: window, queue: .main) { _ in closed() }
            defer { NotificationCenter.default.removeObserver(token) }
            try key(36)
            let pending = try #require(controller.task)
            try key(53)
            #expect(pending.isCancelled)
            await pending.value
        }
        #expect(opened == [a.path])
        #expect(changes.count == 4)
    }

    @Test func returnFromSearchClosesPanelOnSuccess() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "launch.txt")
        try Data().write(to: file)
        let item = try await QuickLaunchItem.inspect(file)
        var opened: [String] = []
        let controller = QuickLaunchPanelController()
        let window = controller.window
        defer { window.close() }
        let success = QuickLaunchActions(workspaces: { [] }, switchWorkspace: { _ in false },
                                         navigate: { _ in false }, open: { opened.append($0.path); return true })
        controller.configure(records: [item.record], actions: success) { _ in Issue.record("Launching changed the list") }
        let search = try #require(window.initialFirstResponder as? NSSearchField)
        #expect(window.makeFirstResponder(search))
        try await confirmation("Return opens the first match and closes the panel") { closed in
            let token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                               object: window, queue: .main) { _ in closed() }
            defer { NotificationCenter.default.removeObserver(token) }
            try send(36, to: window)
            await controller.task?.value
        }
        #expect(opened == [file.path])
    }
}
