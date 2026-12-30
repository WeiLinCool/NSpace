import AppKit
import NSpaceContracts
import NSpaceKernel
import Testing
@testable import NSpaceApp

/// 这个内核只装记录器，绝不注册文件操作节点。
private actor FilterRequestRecorder: OperationNode {
    private(set) var requests: [[URL]] = []

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        #expect(spec.kind == .trash)
        requests.append(spec.sources)
        return OperationReceipt(id: context.operationID, filesDone: 0, bytesDone: 0, duration: 0)
    }
}

@MainActor @Suite(.serialized)
struct PaneFilterScopeTests {
    private let alpha = ["alpha-note.txt", "a", "b", "c", "d"]
    private let bravo = ["bravo-note.txt", "e", "f", "g", "h", "i"]

    private func withGrid(_ test: @MainActor (PaneGridController, URL, URL, FilterRequestRecorder) async throws -> Void) async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-filter-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func folder(_ name: String, files: [String]) throws -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            for file in files { try Data([1]).write(to: dir.appendingPathComponent(file)) }
            return dir
        }
        let a = try folder("Alpha", files: alpha), b = try folder("Bravo", files: bravo)
        let kernel = OperationKernel(), recorder = FilterRequestRecorder()
        await kernel.register(recorder, for: [.trash])
        let grid = PaneGridController(initialDirectory: a)
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        grid.coordinator = FileOpsCoordinator(kernel: kernel, grid: grid, pasteboard: clipboard)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 920, height: 480),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = grid
        window.setContentSize(NSSize(width: 920, height: 480))
        defer {
            #expect(!window.isVisible)
            grid.visiblePanes.forEach { $0.suspendPane(); $0.activeTab.model.stopWatching() }
            window.close()
        }
        grid.activePane.setViewMode(.list)
        try await loaded(grid.activePane)
        try await test(grid, a, b, recorder)
        for (dir, files) in [(a, alpha), (b, bravo)] {
            for file in files { #expect(try Data(contentsOf: dir.appendingPathComponent(file)) == Data([1])) }
        }
    }

    private func loaded(_ pane: PaneViewController) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        func busy() -> Bool {
            let tab = pane.activeTab
            return tab.model.isLoading || (tab.viewMode == .columns && tab.columnVC?.columns.last?.isLoading != false)
        }
        while busy(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!busy())
        pane.view.window?.contentView?.layoutSubtreeIfNeeded()
    }

    private func bar(_ pane: PaneViewController) throws -> PaneFilterBar {
        try #require(pane.view.subviews.compactMap { $0 as? PaneFilterBar }.first)
    }

    private func filter(_ query: String, in pane: PaneViewController) throws {
        let bar = try bar(pane)
        if bar.isHidden { pane.toggleFilterBar(nil) } else { bar.focusField() }
        let editor = try #require(pane.view.window?.firstResponder as? NSTextView)
        editor.insertText(query, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        #expect(pane.activeTab.model.filterQuery == query)
    }

    private func check(_ pane: PaneViewController, query: String = "", shown: Int, total: Int) throws {
        let bar = try bar(pane)
        let fields = bar.subviews.compactMap { $0 as? NSTextField }
        let status = try #require(pane.view.subviews.compactMap { $0 as? StatusBarView }.first)
        let count = status.subviews.compactMap { $0 as? NSTextField }.first
        #expect(bar.isHidden == query.isEmpty)
        #expect(fields.first(where: \.isEditable)?.stringValue == query)
        #expect(fields.first { !$0.isEditable }?.stringValue == (query.isEmpty ? "" : L10n.f("filter.count", shown, total)))
        #expect(count?.stringValue == (query.isEmpty ? L10n.f("status.items", total) : L10n.f("status.filteredItems", shown, total)))
        #expect(pane.activeTab.model.filterQuery == query)
        #expect(pane.activeTab.model.items.count == shown)
        #expect(pane.activeTab.model.allItems.count == total)
        if pane.activeTab.viewMode == .columns { #expect(pane.activeTab.columnVC?.statusCounts.items == shown) }
    }

    private func selectAll(_ pane: PaneViewController) throws -> Set<String> {
        pane.focusFileView()
        let first = try #require(pane.view.window?.firstResponder)
        try #require(first === pane.focusTarget)
        try #require(first.tryToPerform(#selector(NSText.selectAll(_:)), with: nil))
        return Set(pane.currentSelectedItems().map { $0.url.lastPathComponent })
    }

    private func capture(_ pane: PaneViewController, in dir: URL, files: [String],
                         recorder: FilterRequestRecorder) async throws {
        let before = await recorder.requests.count
        #expect(try selectAll(pane) == Set(files))
        #expect(pane.currentSelectionCount == files.count)
        let action = #selector(FileListViewController.moveToTrash(_:))
        var responder = pane.view.window?.firstResponder
        while let current = responder, !current.responds(to: action) { responder = current.nextResponder }
        let owner = try #require(responder as? any FilePaneContent)
        try #require(owner.parent === pane && owner.coordinator != nil && owner.coordinator === pane.coordinator)
        try #require(owner.tryToPerform(action, with: nil))
        let deadline = ContinuousClock.now + .seconds(5)
        while await recorder.requests.count == before, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let requests = await recorder.requests
        try #require(requests.count == before + 1)
        #expect(Set(requests[before].map { $0.resolvingSymlinksInPath() }) ==
                Set(files.map { dir.appendingPathComponent($0).resolvingSymlinksInPath() }))
    }

    @Test func switchingEitherWayClearsEditorAndSelectionBeforeReload() async throws {
        try await withGrid { grid, a, b, recorder in
            let pane = grid.activePane
            grid.syncActiveWorkspace()
            var other = grid.activeWorkspaces.activeState
            other.tab.path = b.path
            grid.activeWorkspaces.append(other, limit: 0, history: ([], []))
            grid.restoreActiveWorkspace()
            try await loaded(pane)
            for (index, dir, files, previous) in [(0, a, alpha, bravo), (1, b, bravo, alpha)] {
                try filter("note", in: pane)
                try check(pane, query: "note", shown: 1, total: previous.count)
                try await capture(pane, in: pane.activeTab.model.directory, files: [previous[0]], recorder: recorder)
                try bar(pane).focusField() // 共享 field editor 尚在编辑，直接换标签。
                pane.reloadActiveList()
                grid.syncActiveWorkspace()
                grid.activeWorkspaces.switchTo(index)
                grid.restoreActiveWorkspace()
                try check(pane, shown: 0, total: 0)
                #expect(try selectAll(pane).isEmpty)
                try await loaded(pane)
                try check(pane, shown: files.count, total: files.count)
                try await capture(pane, in: dir, files: files, recorder: recorder)
            }
        }
    }

    @Test func equalSnapshotsDoNotShareFiltersOrSelections() async throws {
        try await withGrid { grid, _, _, _ in
            let pane = grid.activePane
            let firstID = grid.activeWorkspaces.activeID
            for step in 0..<3 {
                try filter("note", in: pane)
                #expect(try selectAll(pane) == [alpha[0]])
                grid.syncActiveWorkspace()
                if step == 0 {
                    grid.activeWorkspaces.duplicate(at: 0, limit: 0)
                    grid.restoreActiveWorkspace()
                    #expect(grid.activeWorkspaces.activeID != firstID)
                } else if step == 1 {
                    grid.activeWorkspaces.switchTo(0)
                    grid.restoreActiveWorkspace()
                    #expect(grid.activeWorkspaces.activeID == firstID)
                } else {
                    grid.restoreWorkspaces(grid.workspaceSnapshot())
                    #expect(grid.activeWorkspaces.activeID == firstID)
                }
                #expect(pane.currentSelectionCount == 0)
                try await loaded(pane)
                try check(pane, shown: alpha.count, total: alpha.count)
                #expect(pane.currentSelectionCount == 0)
            }
        }
    }

    @Test func restoringCollapsedPaneClearsFilterWithoutResumingIt() async throws {
        try await withGrid { grid, _, _, _ in
            grid.apply(layout: .dualH)
            grid.setActivePane(1)
            let right = grid.activePane
            try await loaded(right)
            try filter("note", in: right)
            grid.apply(layout: .single)
            grid.restoreWorkspaces(grid.workspaceSnapshot())
            #expect(right.isPaneSuspended && right.activeTab.model.isSuspended)
            #expect(!right.activeTab.model.isWatching)
            grid.apply(layout: .dualH)
            try await loaded(right)
            try check(right, shown: alpha.count, total: alpha.count)
        }
    }

    @Test func filteringDuringReloadAndRemountNeverSelectsStaleRows() async throws {
        try await withGrid { grid, a, _, recorder in
            let pane = grid.activePane
            pane.setViewMode(.columns)
            try await loaded(pane)
            pane.setViewMode(.list)
            try filter("note", in: pane)
            for mode in [PaneViewMode.icons, .columns, .list] {
                pane.reloadActiveList()
                pane.setViewMode(mode)
                #expect(try selectAll(pane).isSubset(of: [alpha[0]]))
                try await loaded(pane)
                try check(pane, query: "note", shown: 1, total: alpha.count)
                try await capture(pane, in: a, files: [alpha[0]], recorder: recorder)
                try check(pane, query: "note", shown: 1, total: alpha.count)
                pane.reloadActiveList()
                try filter("unmatched", in: pane)
                #expect(try selectAll(pane).isEmpty)
                try await loaded(pane)
                try check(pane, query: "unmatched", shown: 0, total: alpha.count)
                #expect(try selectAll(pane).isEmpty)
                try filter("note", in: pane)
                try await loaded(pane)
            }
            pane.setFilterBarVisible(false)
            try check(pane, shown: alpha.count, total: alpha.count)
        }
    }

    @Test func emptySelectionSurvivesViewChangesAndRefreshCountsNewMatches() async throws {
        try await withGrid { grid, a, _, recorder in
            let pane = grid.activePane
            pane.activeTab.model.filterQuery = "note"
            try check(pane, query: "note", shown: 1, total: alpha.count)
            pane.setViewMode(.columns)
            try await loaded(pane)
            #expect(try selectAll(pane) == [alpha[0]])
            pane.setViewMode(.list)
            #expect(pane.currentSelectionCount == 1)
            pane.uiTestClearSelection()
            pane.setViewMode(.columns)
            #expect(pane.currentSelectionCount == 0)
            try await loaded(pane)
            #expect(pane.currentSelectionCount == 0)
            let added = "new-NOTE.txt"
            try Data([2]).write(to: a.appendingPathComponent(added))
            pane.reloadActiveList()
            try await loaded(pane)
            try check(pane, query: "note", shown: 2, total: alpha.count + 1)
            try await capture(pane, in: a, files: [alpha[0], added], recorder: recorder)
            #expect(try Data(contentsOf: a.appendingPathComponent(added)) == Data([2]))
        }
    }

    @Test(arguments: [PaneViewMode.list, .icons, .columns])
    func navigationNeverPublishesTheUnfilteredPreviousDirectory(_ mode: PaneViewMode) async throws {
        try await withGrid { grid, _, b, _ in
            let pane = grid.activePane
            pane.setViewMode(mode)
            try filter("note", in: pane)
            try await loaded(pane)
            #expect(try selectAll(pane) == [alpha[0]])
            grid.onActiveStatusChange = { [weak pane] in
                guard let pane else { return }
                #expect(pane.activeTab.model.items.isEmpty)
                #expect(pane.currentSelectionCount == 0)
            }
            pane.navigate(to: b)
            grid.onActiveStatusChange = nil
            try check(pane, shown: 0, total: 0)
            #expect(pane.activeTab.columnVC?.columns.last?.desiredSelection.isEmpty != false)
            try await loaded(pane)
            try check(pane, shown: bravo.count, total: bravo.count)
        }
    }
}
