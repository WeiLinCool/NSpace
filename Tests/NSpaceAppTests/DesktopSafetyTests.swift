import AppKit
import ColorRulesEngine
import NSpaceContracts
import NSpaceKernel
import SessionStore
import Testing
@testable import NSpaceApp

extension DesktopTests {
    private func child(_ name: String, of root: URL) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func start(_ browser: DesktopBrowserController) async throws {
        _ = browser.view
        browser.model.configureInitial(includeHidden: false, sort: SortSpec())
        try await snapshot(browser.model) { browser.setVisible(true) }
    }

    @Test func stopWhileAWatchEventIsInFlightDoesNotRestartOrPublish() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let returned = AsyncStream<Void>.makeStream()
        let model = DirectoryViewModel(directory: root) { _ in
            entered.continuation.yield(())
            for await _ in release.stream { break }
            returned.continuation.yield(())
        }
        defer {
            model.stopWatching()
            entered.continuation.finish()
            release.continuation.finish()
            returned.continuation.finish()
        }
        try await snapshot(model) { model.resume() }
        try Data([1]).write(to: root.appendingPathComponent("pending.txt"))
        try await waitForEvent(entered.stream)
        var callbacks = 0
        model.addOnUpdate { callbacks += 1 }
        model.reload()
        model.stopWatching()
        release.continuation.finish()
        try await waitForEvent(returned.stream)
        // 包含迟到的视图装载和残留通知，不允许任何一条路径重开流。
        model.resume()
        model.reload()
        model.navigate(to: root)
        await Task.yield()
        #expect(!model.isWatching && !model.isLoading && model.items.isEmpty && callbacks == 0)
    }

    @Test func navigationInvalidatesListAndGridBeforeReadCompletes() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let from = try child("from", of: root)
        let to = try child("to", of: root)
        let old = from.appendingPathComponent("same.txt")
        let new = to.appendingPathComponent("same.txt")
        try Data([1]).write(to: old)
        try Data([2]).write(to: new)
        let model = DirectoryViewModel(directory: from)
        defer { model.stopWatching() }
        let list = FileListViewController(model: model)
        let icons = FileIconGridViewController(model: model)
        let ops = FileOpsCoordinator(kernel: OperationKernel(), grid: PaneGridController(initialDirectory: from))
        list.coordinator = ops
        icons.coordinator = ops
        try await snapshot(model) { _ = list.view; _ = icons.view }
        list.select(urls: [old])
        icons.select(urls: [old])
        try #require(list.selectedURLs == [old] && icons.selectedURLs == [old])
        let trash = NSMenuItem(title: "", action: #selector(FileListViewController.moveToTrash(_:)), keyEquivalent: "")
        let delete = NSMenuItem(title: "", action: #selector(FileListViewController.deleteImmediately(_:)), keyEquivalent: "")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await snapshot(model) {
            model.navigate(to: to)
            #expect(model.isLoading && model.items.isEmpty && model.allItems.isEmpty)
            #expect(list.selectedURLs.isEmpty && icons.selectedURLs.isEmpty)
            #expect(!list.validateMenuItem(trash) && !icons.validateMenuItem(delete))
            list.copyPath(to: board)
            #expect(board.string(forType: .string) == to.path)
            icons.copyPath(to: board)
            #expect(board.string(forType: .string) == to.path)
            list.prepareReveal(new, rename: false, focus: false)
        }
        #expect(list.selectedURLs == [new] && icons.selectedURLs.isEmpty)
        try await snapshot(model) { model.navigate(to: to) }
        #expect(list.selectedURLs == [new])
    }

    @Test func firstMountWithoutAListReadsAndWatches() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for mode in [PaneViewMode.icons, .columns] {
            let folder = try child("mode-\(mode.rawValue)", of: root)
            let first = folder.appendingPathComponent("first.txt")
            let next = folder.appendingPathComponent("next.txt")
            try Data([1]).write(to: first)
            let pane = PaneViewController(directory: root)
            let state = SessionPane(tab: SessionTab(path: folder.path, viewMode: mode.rawValue))
            pane.restoreSession(state)
            let model = pane.activeTab.model
            let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                                styleMask: .borderless, backing: .buffered, defer: true)
            host.isReleasedWhenClosed = false
            host.isRestorable = false
            defer { model.stopWatching(); host.contentViewController = nil; host.close() }
            try await snapshot(model) { host.contentViewController = pane }
            #expect(model.items.map(\.url) == [first] && model.isWatching)
            #expect(pane.activeTab.viewMode == mode)
            let changed = AsyncStream<Void>.makeStream()
            defer { changed.continuation.finish() }
            if mode == .icons {
                pane.reveal(first)
                #expect(pane.currentSelectedItems().map(\.url) == [first])
            } else {
                let column = try #require(pane.activeTab.columnVC)
                pane.onStatusChange = { [weak column] in
                    if column?.uiTestFocusedColumnItemURLs.contains(next) == true {
                        changed.continuation.yield(())
                    }
                }
            }
            try await snapshot(model, matching: { $0.items.contains { $0.url == next } }) {
                try Data([2]).write(to: next)
            }
            if mode == .columns { try await waitForEvent(changed.stream) }
            #expect(model.items.count == 2 && !host.isVisible)
            pane.suspendPane()
            #expect(!model.isWatching)
        }
    }

    @Test(arguments: [true, false])
    func ancestorMoveBlocksCommandsAndProtectsOtherPaneInput(handoffFirst: Bool) async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = try child("parent", of: root)
        let folder = try child("nested", of: parent)
        let file = folder.appendingPathComponent("target.txt")
        try Data([1]).write(to: file)
        let other = try child("other", of: root)
        let previous = other.appendingPathComponent("previous.txt")
        try Data([2]).write(to: previous)
        let pane = PaneViewController(directory: other)
        defer { pane.activeTab.model.stopWatching() }
        try await snapshot(pane.activeTab.model) { _ = pane.view; pane.setViewMode(.list) }
        pane.activeTab.listVC.select(urls: [previous])
        pane.uiTestBeginPathEditing(seed: "unfinished")
        var requests = 0
        let ops = FileOpsCoordinator(kernel: OperationKernel(), grid: PaneGridController(initialDirectory: other))
        let browser = DesktopBrowserController(root: folder, coordinator: { ops },
            openInNSpace: { dir, _ in requests += 1; pane.navigate(to: dir) },
            openFile: { _ in requests += 1; return false })
        defer { browser.stop() }
        try await start(browser)
        browser.collection.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        try #require(browser.selectedItems.map(\.url) == [file])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("unchanged", forType: .string)
        try await snapshot(browser.model) {
            try FileManager.default.moveItem(at: parent, to: root.appendingPathComponent("moved"))
            // 不让出主线程，保证此时尚未收到 FSEvents。
            if handoffFirst { browser.showInWindow(nil) }
            browser.openSelected(nil)
            browser.showInWindow(nil)
            browser.copyPath(to: board)
            #expect(browser.selectedItems.isEmpty && !browser.windowButton.isEnabled)
        }
        browser.showInWindow(nil)
        #expect(browser.model.items.isEmpty && requests == 0)
        #expect(board.string(forType: .string) == "unchanged")
        #expect(pane.uiTestIsPathEditing && pane.uiTestPathEditorText == "unfinished")
        #expect(pane.activeTab.listVC.selectedURLs == [previous])
    }

    @Test func goingBackDoesNotRevealAReplacementFolder() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try child("child", of: root)
        let browser = DesktopBrowserController(root: root, coordinator: { nil },
            openInNSpace: { _, _ in Issue.record("Unexpected handoff") },
            openFile: { _ in Issue.record("Unexpected open"); return false })
        defer { browser.stop() }
        try await start(browser)
        try await snapshot(browser.model) {
            browser.collection.onDoubleClick?(IndexPath(item: 0, section: 0))
        }
        try #require(browser.model.directory == original)
        try FileManager.default.moveItem(at: original, to: root.appendingPathComponent("renamed"))
        _ = try child("child", of: root)
        try await snapshot(browser.model) { browser.goBack(nil) }
        #expect(browser.atRoot && browser.model.items.count == 2)
        #expect(browser.selectedItems.isEmpty)
    }

    @Test func ancestorMoveAutomaticallyInvalidatesWithoutAction() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = try child("ancestor", of: root)
        let folder = try child("nested", of: parent)
        try Data([1]).write(to: folder.appendingPathComponent("file.txt"))
        let browser = DesktopBrowserController(root: folder, coordinator: { nil },
            openInNSpace: { _, _ in Issue.record("Missing folder was forwarded") },
            openFile: { _ in Issue.record("Stale URL was opened"); return false })
        defer { browser.stop() }
        try await start(browser)
        browser.collection.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        try await snapshot(browser.model, matching: { $0.items.isEmpty }) {
            try FileManager.default.moveItem(at: parent, to: root.appendingPathComponent("moved"))
        }
        #expect(browser.selectedItems.isEmpty && !browser.windowButton.isEnabled)
        browser.showInWindow(nil)
        browser.openSelected(nil)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await snapshot(browser.model) { browser.refresh(nil) }
        #expect(browser.windowButton.isEnabled && browser.model.isWatching)
        let new = folder.appendingPathComponent("new.txt")
        try await snapshot(browser.model, matching: { $0.items.map(\.url) == [new] }) {
            try Data([2]).write(to: new)
        }
        #expect(browser.selectedItems.isEmpty)
    }

    @Test func selectionDoesNotFollowAReplacementEvenWithSameNameAndType() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try child("folder", of: root)
        let file = folder.appendingPathComponent("same.txt")
        try Data([42]).write(to: file)
        var requests = 0
        let browser = DesktopBrowserController(root: folder, coordinator: { nil },
            openInNSpace: { _, _ in requests += 1 }, openFile: { _ in requests += 1; return true })
        defer { browser.stop() }
        try await start(browser)
        let path = IndexPath(item: 0, section: 0)
        browser.collection.selectionIndexPaths = [path]
        try await snapshot(browser.model) {
            try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("original.txt"))
            try Data([42]).write(to: file)
            browser.refresh(nil)
        }
        #expect(browser.model.items.map(\.url) == [file] && browser.selectedItems.isEmpty)
        browser.collection.selectionIndexPaths = [path]
        let saved = root.appendingPathComponent("saved", isDirectory: true)
        let stamp = Date(timeIntervalSince1970: 1_650_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: folder.path)
        browser.setVisible(false)
        try FileManager.default.moveItem(at: folder, to: saved)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        // 硬链接保留子项 inode，仅凭文件身份无法识别父目录已换。
        try FileManager.default.linkItem(at: saved.appendingPathComponent("same.txt"), to: file)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: folder.path)
        try await snapshot(browser.model) {
            browser.setVisible(true)
            #expect(browser.model.isLoading)
        }
        #expect(browser.selectedItems.isEmpty)
        browser.collection.selectionIndexPaths = [path]
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("last.txt"))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        browser.openSelected(nil)
        #expect(requests == 0 && browser.selectedItems.isEmpty)
    }

    @Test(arguments: [PaneViewMode.list, .icons, .columns])
    func desktopRevealsFlaggedFileInPane(_ mode: PaneViewMode) async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = root.appendingPathComponent("previous.txt")
        // 目标排在旧选区之后，保留原行号不能误通过。
        let target = root.appendingPathComponent("z-flag.txt")
        try Data([1]).write(to: previous)
        try Data([2]).write(to: target)
        try #require(chflags(target.path, UInt32(UF_HIDDEN)) == 0)

        let pane = PaneViewController(directory: root)
        pane.restoreSession(SessionPane(tab: SessionTab(path: root.path, viewMode: PaneViewMode.list.rawValue)))
        let model = pane.activeTab.model
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                            styleMask: .borderless, backing: .buffered, defer: true)
        host.isReleasedWhenClosed = false
        host.isRestorable = false
        defer { model.stopWatching(); host.contentViewController = nil; host.close() }
        try await snapshot(model) { host.contentViewController = pane }
        pane.reveal(previous)
        try #require(!model.includeHidden && pane.currentSelectedItems().map(\.url) == [previous])

        let browser = DesktopBrowserController(root: root, coordinator: { nil }, openInNSpace: { dir, item in
            #expect(dir == model.directory)
            if let item { pane.reveal(item) }
        }, openFile: { _ in false })
        defer { browser.stop() }
        try await start(browser)
        try await snapshot(browser.model) { browser.toggleHiddenFiles(nil) }
        let index = try #require(browser.model.items.firstIndex { $0.url == target && $0.isHidden })
        browser.collection.selectionIndexPaths = [IndexPath(item: index, section: 0)]

        let selected = AsyncStream<Void>.makeStream()
        defer { selected.continuation.finish() }
        pane.onStatusChange = { [weak pane] in
            if pane?.currentSelectedItems().map(\.url) == [target] { selected.continuation.yield(()) }
        }
        // 分栏首次读盘可能还在途，必须以实际选区落位为准。
        pane.setViewMode(mode)
        browser.showInWindow(nil)
        try #require(model.includeHidden)
        try await waitForEvent(selected.stream)
        #expect(pane.currentSelectedItems().map(\.url) == [target])
        #expect(pane.activeTab.viewMode == mode && pane.backHistory.isEmpty && !host.isVisible)

        // 第二次定位时目标已被移走，旧选区和正在输入的地址都应保留。
        let stale = try #require(browser.model.items.firstIndex { $0.url == previous })
        browser.collection.selectionIndexPaths = [IndexPath(item: stale, section: 0)]
        pane.uiTestBeginPathEditing(seed: "unfinished")
        try FileManager.default.moveItem(at: previous, to: root.appendingPathComponent("moved.txt"))
        browser.showInWindow(nil)
        #expect(pane.currentSelectedItems().map(\.url) == [target])
        #expect(pane.uiTestIsPathEditing && pane.uiTestPathEditorText == "unfinished")
    }

    @Test func colorsAndHandoffUseRealHiddenItem() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("flag.txt")
        try Data([1]).write(to: file)
        try #require(chflags(file.path, UInt32(UF_HIDDEN)) == 0)
        var requested: URL?
        var rules = try ColorRuleSet(rules: [ColorRule(match: .hidden, color: .purple)])
        let browser = DesktopBrowserController(root: root, coordinator: { nil },
            openInNSpace: { _, selected in requested = selected }, openFile: { _ in false },
            colorRules: { rules })
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 480),
                            styleMask: .borderless, backing: .buffered, defer: true)
        host.isReleasedWhenClosed = false
        host.isRestorable = false
        host.contentViewController = browser
        defer { browser.stop(); host.contentViewController = nil; host.close() }
        try await start(browser)
        try await snapshot(browser.model) { browser.toggleHiddenFiles(nil) }
        try #require(browser.model.items.first?.isHidden == true)
        browser.view.layoutSubtreeIfNeeded()
        let path = IndexPath(item: 0, section: 0)
        let grid = browser.collection
        grid.selectionIndexPaths = [path]
        let cell = try #require(grid.item(at: path) as? FileIconItem)
        let mark = try #require(cell.view.subviews.compactMap { $0 as? FileColorMark }.first)
        #expect(!mark.isHidden && mark.color == .purple && cell.imageView?.alphaValue == 0.5)
        rules = try ColorRuleSet(rules: [])
        NotificationCenter.default.post(name: ColorRulesBridge.didChange, object: nil)
        #expect(mark.isHidden && browser.selectedItems.map(\.url) == [file])
        browser.showInWindow(nil)
        #expect(requested == file && !host.isVisible)
    }
}
