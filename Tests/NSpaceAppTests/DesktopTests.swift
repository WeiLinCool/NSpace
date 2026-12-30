import AppKit
import NSpaceContracts
import NSpaceKernel
import Testing
@testable import NSpaceApp

@Suite(.serialized)
@MainActor
struct DesktopTests {
    func fixture() throws -> URL {
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        // 与 contentsOfDirectory、FSEvents 返回的真实路径保持一致（/var → /private/var）。
        guard let path = realpath(root.path, nil) else { return root }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    /// 只等下一次投影更新；超时即失败，不轮询 UI。
    func snapshot(_ model: DirectoryViewModel, matching: @escaping (DirectoryViewModel) -> Bool = { _ in true },
                  after action: () throws -> Void) async throws {
        let (stream, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { signal.finish() }
        model.addOnUpdate { [weak model] in
            if let model, !model.isLoading, matching(model) { signal.yield(()) }
        }
        try action()
        try await waitForEvent(stream)
    }

    func waitForEvent(_ stream: AsyncStream<Void>) async throws {
        enum SnapshotError: Error { case timeout }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in stream { return } }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw SnapshotError.timeout
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    @Test func placementOnSecondaryDisplayAndFallback() throws {
        let main = NSRect(x: 0, y: 48, width: 1280, height: 700)
        let left = NSRect(x: -960, y: -200, width: 960, height: 800)
        let initial = try #require(DesktopPlacement.frame(in: [main, left], preserving: nil))
        #expect(initial == NSRect(x: 12, y: 256, width: 400, height: 480))
        let dragged = NSRect(x: -360, y: -240, width: 400, height: 480)
        let fitted = try #require(DesktopPlacement.frame(in: [main, left], preserving: dragged))
        #expect(left.insetBy(dx: 12, dy: 12).contains(fitted))
        #expect(DesktopPlacement.frame(in: [main], preserving: fitted) == initial)
        let small = NSRect(x: -8, y: 0, width: 345, height: 267)
        #expect(DesktopPlacement.frame(in: [small], preserving: nil)?.size == NSSize(width: 320, height: 240))
        #expect(DesktopPlacement.frame(in: [.zero], preserving: fitted) == nil)
    }

    @Test func optInCloseAndRestoreWithoutPresentingAWindow() throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var requests = 0
        var changes: [Bool] = []
        var windows: [NSWindow] = []
        let controller = DesktopController(
            directory: { requests += 1; return root }, coordinator: { nil },
            openInNSpace: { _, _ in Issue.record("Unexpected external window") },
            screenFrames: { [NSRect(x: 0, y: 0, width: 1024, height: 768)] },
            present: { windows.append($0) })
        defer { controller.shutdown() }
        controller.onEnabledChange = { changes.append($0) }
        let toggle = NSMenuItem(title: DesktopText.toggle,
                                action: #selector(DesktopController.toggleDesktop(_:)), keyEquivalent: "")
        controller.setEnabled(false)
        #expect(controller.validateMenuItem(toggle))
        #expect(toggle.state == .off && requests == 0 && windows.isEmpty)
        let originalKey = NSApp.keyWindow
        controller.toggleDesktop(toggle)
        controller.setEnabled(true)
        #expect(controller.validateMenuItem(toggle))
        #expect(toggle.state == .on && requests == 1 && windows.count == 1)
        let window = try #require(windows.first)
        #expect(!window.isVisible && NSApp.keyWindow === originalKey)
        #expect(window.styleMask.contains(.closable))
        #expect(!window.isRestorable && window.isExcludedFromWindowsMenu)
        #expect(window.level.rawValue < NSWindow.Level.normal.rawValue)
        #expect(window.collectionBehavior.contains([.stationary, .ignoresCycle, .canJoinAllSpaces]))
        let browser = try #require(window.contentViewController as? DesktopBrowserController)
        #expect(window.initialFirstResponder === browser.collection)
        #expect(!browser.model.isLoading)
        browser.view.layoutSubtreeIfNeeded()
        #expect(browser.collection.enclosingScrollView?.frame.height ?? 0 > 300)
        #expect(browser.location.frame.width > 40)
        #expect(!browser.homeButton.isEnabled && !browser.backButton.isEnabled)
        browser.closeDesktop(nil)
        #expect(!controller.isEnabled && window.contentViewController == nil)
        #expect(changes == [true, false])
        controller.setEnabled(true)
        #expect(windows.count == 2 && windows.last !== window)
        controller.shutdown()
        #expect(windows.last?.contentViewController == nil)
        #expect(changes == [true, false, true])
    }

    @Test func reconnectRestoresOneHiddenWindowOnlyWhileEnabled() throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var screens: [NSRect] = []
        var windows: [NSWindow] = []
        let controller = DesktopController(directory: { root }, coordinator: { nil }, openInNSpace: { _, _ in },
            screenFrames: { screens }, present: { windows.append($0) })
        defer { controller.shutdown() }
        controller.setEnabled(true)
        #expect(controller.isEnabled && windows.isEmpty)
        let visible = NSRect(x: 0, y: 0, width: 1080, height: 800)
        screens = [visible]
        controller.arrangeWindow()
        controller.arrangeWindow()
        #expect(windows.count == 1)
        let old = try #require(windows.first?.contentViewController as? DesktopBrowserController)
        screens = []
        controller.arrangeWindow()
        #expect(old.stopped && controller.isEnabled)
        screens = [visible]
        controller.arrangeWindow()
        #expect(windows.count == 2 && windows.allSatisfy { !$0.isVisible })
        controller.setEnabled(false)
        controller.arrangeWindow()
        #expect(windows.count == 2 && windows.allSatisfy { $0.contentViewController == nil })
    }

    @Test func arrangeRefreshAndOpenOnlyFixtureItems() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("alpha.txt")
        let data = Data("fixture".utf8)
        try data.write(to: file)
        try data.write(to: root.appendingPathComponent("zeta.txt"))
        var opened: [URL] = []
        var revealed: [URL] = []
        let ops = FileOpsCoordinator(kernel: OperationKernel(), grid: PaneGridController(initialDirectory: root))
        let browser = DesktopBrowserController(root: root, coordinator: { ops },
            openInNSpace: { directory, item in revealed.append(item ?? directory) },
            openFile: { opened.append($0); return true })
        defer { browser.stop() }
        _ = browser.view
        let model = browser.model
        let grid = browser.collection
        model.configureInitial(includeHidden: false, sort: SortSpec())
        try await snapshot(model) { browser.setVisible(true) }
        try #require(model.items.first?.isDirectory == true)
        #expect(model.items.map(\.name) == ["child", "alpha.txt", "zeta.txt"])
        #expect(grid.numberOfItems(inSection: 0) == 3)
        grid.selectionIndexPaths = [IndexPath(item: 1, section: 0)]
        let sort = browser.arrangementMenu()
        let desc = try #require(sort.items.firstIndex { ($0.representedObject as? Bool) == false })
        try await snapshot(model) { sort.performActionForItem(at: desc) }
        #expect(model.items.map(\.name) == ["child", "zeta.txt", "alpha.txt"])
        #expect(browser.selectedItems.map(\.url) == [file])
        browser.openSelected(nil)
        browser.showInWindow(nil)
        #expect(opened == [file] && revealed == [file])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        browser.copyPath(to: board)
        #expect(board.string(forType: .string) == file.path)
        let menu = browser.contextMenu(at: IndexPath(item: 2, section: 0))
        #expect(!menu.items.contains { $0.action == #selector(FileListViewController.moveToTrash(_:)) })
        #expect(!browser.responds(to: #selector(FileListViewController.deleteImmediately(_:))))
        #expect(!browser.responds(to: #selector(FileListViewController.paste(_:))))
        try data.write(to: root.appendingPathComponent("gamma.txt"))
        try await snapshot(model) { browser.refresh(nil) }
        #expect(model.items.count == 4 && browser.selectedItems.map(\.url) == [file])
        try await snapshot(model) { grid.onDoubleClick?(IndexPath(item: 0, section: 0)) }
        #expect(model.directory == folder && model.items.isEmpty && browser.selectedItems.isEmpty)
        #expect(browser.backButton.isEnabled && browser.homeButton.isEnabled)
        try await snapshot(model) { browser.goBack(nil) }
        #expect(browser.atRoot && browser.selectedItems.map(\.url) == [folder])
        try await snapshot(model) { browser.goForward(nil) }
        #expect(model.directory == folder)
        try await snapshot(model) { browser.goUpFolder(nil) }
        browser.goUpFolder(nil)
        #expect(model.directory.standardizedFileURL.path == root.standardizedFileURL.path)
        #expect(browser.atRoot)
        browser.setVisible(false)
        #expect(model.isSuspended)
        try data.write(to: root.appendingPathComponent("during-suspension.txt"))
        try await snapshot(model) { browser.setVisible(true) }
        #expect(!model.isSuspended)
        #expect(model.items.contains { $0.name == "during-suspension.txt" })
        #expect(try Data(contentsOf: file) == data)
        browser.stop()
        browser.refresh(nil)
        #expect(model.isSuspended && !model.isLoading)
    }

    @Test func unavailableFolderCanBeRefreshedInPlace() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        let browser = DesktopBrowserController(root: missing, coordinator: { nil },
                                               openInNSpace: { _, _ in Issue.record("Unexpected navigation") })
        defer { browser.stop() }
        let label = try #require(browser.view.subviews.compactMap { $0 as? NSTextField }.first)
        try await snapshot(browser.model) { browser.setVisible(true) }
        #expect(!label.isHidden && label.stringValue == DesktopText.unavailable)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)
        try await snapshot(browser.model) { browser.refresh(nil) }
        #expect(!label.isHidden && label.stringValue == L10n.t("empty.folder"))
        #expect(browser.model.directory == missing)
    }
}
