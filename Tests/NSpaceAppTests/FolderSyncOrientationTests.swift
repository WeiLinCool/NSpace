import AppKit
import FolderSyncEngine
import Testing
@testable import NSpaceApp

@MainActor
private final class SyncCloseHost: NSWindow {
    private(set) var didClose = false

    override func close() {
        didClose = true
        super.close()
    }
}

/// 只在测试进程内布局，不展示面板、不开主窗口。所有目录都来自本次临时夹具。
@MainActor
struct FolderSyncOrientationTests {
    private struct Fixture {
        let root: URL
        let left: URL
        let right: URL
        let grid: PaneGridController
        let name = "conflict.txt"

        @MainActor init() throws {
            _ = NSApplication.shared
            root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-sync-geometry-\(UUID())", isDirectory: true)
            left = root.appendingPathComponent("left", isDirectory: true)
            right = root.appendingPathComponent("right", isDirectory: true)
            grid = PaneGridController(initialDirectory: root)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            do {
                for (dir, contents) in [(left, "LEFT"), (right, "RIGHT")] {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                    try Data(contents.utf8).write(to: dir.appendingPathComponent(name))
                }
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
            grid.view.frame = NSRect(x: 0, y: 0, width: 1200, height: 640)
            grid.apply(layout: .dualH)
            grid.visiblePanes[0].navigate(to: left)
            grid.visiblePanes[1].navigate(to: right)
            grid.view.layoutSubtreeIfNeeded()
        }

        func contents() throws -> [String] {
            try [left, right].map { try String(contentsOf: $0.appendingPathComponent(name), encoding: .utf8) }
        }

        @MainActor func cleanup() {
            grid.visiblePanes.forEach { $0.suspendPane() }
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record(error) }
        }
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    private func button(_ action: String, in sheet: FolderSyncSheet) throws -> NSButton {
        let content = try #require(sheet.panel.contentView)
        content.layoutSubtreeIfNeeded()
        let buttons = descendants(content).compactMap { $0 as? NSButton }
        return try #require(buttons.first { $0.action == NSSelectorFromString(action) })
    }

    private func send(_ control: NSControl) throws {
        try #require(control.isEnabled && !control.isHiddenOrHasHiddenAncestor)
        let action = try #require(control.action)
        try #require(control.sendAction(action, to: control.target))
    }

    enum CloseStage: CaseIterable, Sendable { case idle, preview, confirmed, comparing, executing }

    /// 使用真正的 beginSheet。仅在未挂载的 NSPanel 上测试会漏掉系统关闭钮消失的情况。
    @Test(arguments: CloseStage.allCases)
    func standardCloseFollowsSheetState(_ stage: CloseStage) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let host = SyncCloseHost(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 720),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        let sheet = try #require(FolderSyncSheet(grid: f.grid))
        for window in [host as NSWindow, sheet.panel] {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.animationBehavior = .none
            window.isRestorable = false
        }
        sheet.present(in: host)
        defer {
            if sheet.panel.sheetParent === host { host.endSheet(sheet.panel) }
            host.close()
        }
        try #require(sheet.panel.sheetParent === host)
        try #require(sheet.panel.styleMask.contains(.closable))
        if stage != .idle {
            try send(button("compare", in: sheet))
            if stage != .comparing { await sheet.work?.value }
        }
        if stage == .confirmed || stage == .executing {
            try chooseConflict(sheet, toRight: true)
            let consent = try button("updateControls", in: sheet)
            consent.state = .on
            try send(consent)
            if stage == .executing { try send(button("advance", in: sheet)) }
        }
        // closeTopmost: 对父窗附属面板和作为 key 的面板均发送 performClose:。
        switch stage {
        case .confirmed:
            sheet.panel.performClose(nil)
            try #require(sheet.panel.sheetParent === host)
            #expect(try button("updateControls", in: sheet).state == .off)
            #expect(try button("advance", in: sheet).title == L10n.t("folderSync.review"))
        case .comparing, .executing:
            // 同一主线程回合内关闭，确定地在任务获得执行机会前提出取消。
            let operation = try #require(sheet.work)
            sheet.panel.performClose(nil)
            sheet.panel.performClose(nil)
            #expect(operation.isCancelled)
            #expect(try !button("cancelOrClose", in: sheet).isEnabled)
            await operation.value
            try #require(sheet.panel.sheetParent === host)
            #expect(sheet.work == nil)
            #expect(try button("cancelOrClose", in: sheet).title == L10n.t("folderSync.close"))
        case .idle, .preview:
            break
        }
        sheet.panel.performClose(nil)
        for _ in 0..<50 {
            if sheet.panel.sheetParent == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(sheet.panel.sheetParent == nil)
        #expect(host.attachedSheet == nil)
        #expect(!host.didClose)
        #expect(try f.contents() == ["LEFT", "RIGHT"])
    }

    private func chooseConflict(_ sheet: FolderSyncSheet, toRight: Bool, mixed: Bool = false) throws {
        let content = try #require(sheet.panel.contentView)
        content.layoutSubtreeIfNeeded()
        let table = try #require(descendants(content).compactMap { $0 as? NSTableView }.first)
        try #require(table.numberOfRows == (mixed ? 2 : 1))
        let index = table.column(withIdentifier: .init("direction"))
        for row in 0..<table.numberOfRows {
            let popup = try #require(table.view(atColumn: index, row: row, makeIfNecessary: true) as? NSPopUpButton)
            let forward = row == 0 ? toRight : !toRight
            popup.selectItem(at: forward ? 1 : 2)
            #expect(popup.titleOfSelectedItem == L10n.t(forward ? "folderSync.toRight" : "folderSync.toLeft"))
            try send(popup)
        }
        try send(button("advance", in: sheet))
        let titles = descendants(content).compactMap { $0 as? NSButton }
            .filter { $0.action == NSSelectorFromString("chooseFolder:") }.map(\.title)
        let left = L10n.t("folderSync.left"), right = L10n.t("folderSync.right")
        let source = L10n.t("conflict.source"), target = L10n.t("conflict.existing")
        #expect(titles.contains(mixed ? left : left + " · " + (toRight ? source : target)))
        #expect(titles.contains(mixed ? right : right + " · " + (toRight ? target : source)))
    }

    @Test(arguments: [0, 1])
    func dualHUsesVisualOrderThroughConfirmation(active: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let grid = fixture.grid
        grid.setActivePane(active)
        let frames = grid.visiblePanes.map { $0.view.convert($0.view.bounds, to: grid.view) }
        try #require(frames[0].width > 0 && frames[1].width > 0 && frames[0].maxX <= frames[1].minX)
        let sheet = try #require(FolderSyncSheet(grid: grid))
        #expect(!sheet.panel.isVisible)
        #expect(sheet.left.path == fixture.left.path)
        #expect(sheet.right?.path == fixture.right.path)
        try send(button("compare", in: sheet))
        await sheet.work?.value
        try chooseConflict(sheet, toRight: true)
        try assertRoute(sheet, source: fixture.left, target: fixture.right, file: fixture.name)
        let start = try button("advance", in: sheet)
        #expect(!start.isEnabled)
        let confirm = try button("updateControls", in: sheet)
        confirm.state = .on
        try send(confirm)
        #expect(start.isEnabled)
        try send(button("cancelOrClose", in: sheet))
        #expect(sheet.work == nil)
        #expect(try fixture.contents() == ["LEFT", "RIGHT"])
        try send(button("advance", in: sheet))
        try #require(confirm.state == .off && !start.isEnabled)
        confirm.state = .on
        try send(confirm)
        try send(start)
        await sheet.work?.value
        #expect(try fixture.contents() == ["LEFT", "LEFT"])
        #expect(grid.activePaneIndex == active)
        #expect(grid.visiblePanes.map { $0.activeTab.browser.current.path } == [fixture.left.path, fixture.right.path])
        #expect(!sheet.panel.isVisible)
    }

    @Test(arguments: [false, true])
    func reverseDirectionAndManualFolders(manual: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let grid = fixture.grid
        grid.setActivePane(1)
        let sheet = try #require(FolderSyncSheet(grid: grid))
        if manual {
            sheet.applyChosenDirectory(fixture.right, onLeft: true)
            sheet.applyChosenDirectory(fixture.left, onLeft: false)
        }
        grid.setActivePane(0)
        try send(button("compare", in: sheet))
        await sheet.work?.value
        try chooseConflict(sheet, toRight: manual)
        try assertRoute(sheet, source: fixture.right, target: fixture.left, file: fixture.name)
        try #require(sheet.left.path == (manual ? fixture.right.path : fixture.left.path))
        try #require(sheet.right?.path == (manual ? fixture.left.path : fixture.right.path))
        let confirm = try button("updateControls", in: sheet)
        confirm.state = .on
        try send(confirm)
        try send(button("advance", in: sheet))
        await sheet.work?.value
        #expect(try fixture.contents() == ["RIGHT", "RIGHT"])
    }

    @Test func otherLayoutsAndNavigationRetainTheirPairing() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let grid = fixture.grid
        for layout in [PaneLayout.dualV, .tripleH, .quad, .single] {
            grid.apply(layout: layout)
            for (index, pane) in grid.visiblePanes.enumerated() {
                let folder = fixture.root.appendingPathComponent("pane-\(index)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                pane.navigate(to: folder)
            }
            let urls = grid.visiblePanes.map { $0.activeTab.browser.current.path }
            for index in grid.visiblePanes.indices {
                grid.setActivePane(index)
                let sheet = try #require(FolderSyncSheet(grid: grid))
                #expect(sheet.left.path == urls[index])
                #expect(sheet.right?.path == (urls.count == 1 ? nil : urls[(index + 1) % urls.count]))
            }
        }
        grid.apply(layout: .dualH)
        grid.visiblePanes[0].navigate(to: fixture.left)
        grid.visiblePanes[1].navigate(to: fixture.right)
        grid.setActivePane(1)
        grid.syncOtherPane()
        #expect(grid.visiblePanes.allSatisfy { $0.activeTab.browser.current.path == fixture.right.path })
        #expect(try fixture.contents() == ["LEFT", "RIGHT"])
    }

    @Test func mixedDirectionsAreConfirmedPerRow() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let second = "second.txt"
        for root in [fixture.left, fixture.right] {
            try Data(root.lastPathComponent.utf8).write(to: root.appendingPathComponent(second))
        }
        fixture.grid.setActivePane(1)
        let sheet = try #require(FolderSyncSheet(grid: fixture.grid))
        try send(button("compare", in: sheet))
        await sheet.work?.value
        try chooseConflict(sheet, toRight: true, mixed: true)
        try assertRoute(sheet, source: fixture.left, target: fixture.right, file: fixture.name)
        try assertRoute(sheet, source: fixture.right, target: fixture.left, file: second, row: 1)
        let confirm = try button("updateControls", in: sheet)
        confirm.state = .on
        try send(confirm)
        try send(button("advance", in: sheet))
        await sheet.work?.value
        #expect(try fixture.contents() == ["LEFT", "LEFT"])
        for root in [fixture.left, fixture.right] {
            #expect(try String(contentsOf: root.appendingPathComponent(second), encoding: .utf8) == "right")
        }
    }

    private func assertRoute(_ sheet: FolderSyncSheet, source: URL, target: URL, file: String, row: Int = 0) throws {
        let root = try #require(sheet.panel.contentView)
        root.layoutSubtreeIfNeeded()
        let table = try #require(descendants(root).compactMap { $0 as? NSTableView }.first)
        let column = table.column(withIdentifier: .init("direction"))
        let cell = try #require(table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField)
        let tooltip = try #require(cell.toolTip)
        #expect(tooltip == L10n.t("conflict.source") + " · " + source.appendingPathComponent(file).path
                + "\n" + L10n.t("conflict.existing") + " · " + target.appendingPathComponent(file).path)
    }

    @Test(arguments: [false, true])
    func reverseBulkSelectionDoesNotCopyStagingOrOriginal(afterExchange: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let left = f.left, right = f.right
        defer { _ = chmod(right.path, 0o700) }
        let ordinary = ".nspace-sync-" + UUID().uuidString
        try Data("personal".utf8).write(to: right.appendingPathComponent(ordinary))
        let plan = try await FolderSyncNode.compare(left: left, right: right)
        let name = f.name
        let receipt = try await Task {
            try await FolderSyncNode.execute(plan, selections: [name: .leftToRight],
                                             confirmed: true, replaceExisting: true) { event in
                if event.bytesCompleted > 0 && event.verifyingReplacement == afterExchange {
                    #expect(chmod(right.path, 0o500) == 0)
                    if !afterExchange { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
        }.value
        try #require(chmod(right.path, 0o700) == 0)
        let issue = try #require(receipt.failures.first)
        let path: String
        if afterExchange {
            guard case .originalRetained(let location) = issue.reason else {
                Issue.record("Expected the original to be retained")
                return
            }
            path = location
        } else {
            path = try #require(issue.cleanupIssue?.path)
            let result = FolderSyncFeedback.result(receipt, copied: "0")
            #expect(result.text(showDiagnostics: false).contains(path))
        }
        let artifact = URL(fileURLWithPath: path)
        let sheet = try #require(FolderSyncSheet(grid: f.grid))
        try send(button("compare", in: sheet))
        await sheet.work?.value
        let content = try #require(sheet.panel.contentView)
        content.layoutSubtreeIfNeeded()
        let scroll = try #require(content.subviews.compactMap { $0 as? FolderSyncTable }.first)
        let table = try #require(scroll.documentView as? NSTableView)
        let paths = table.column(withIdentifier: .init("path"))
        let row = try #require((0..<table.numberOfRows).first { i in
            (table.view(atColumn: paths, row: i, makeIfNecessary: true) as? NSTextField)?.stringValue
                == artifact.lastPathComponent
        })
        let status = table.column(withIdentifier: .init("status"))
        let cell = table.view(atColumn: status, row: row, makeIfNecessary: true) as? NSTextField
        #expect(cell?.stringValue == SyncText.get("sync.recoveryItem"))
        let batch = try #require(descendants(content).compactMap { $0 as? NSButton }.first {
            $0.title == L10n.t("folderSync.selectRight")
        })
        try send(batch)
        #expect(scroll.selection.directions == [ordinary: .rightToLeft])
        try send(button("advance", in: sheet))
        try send(button("advance", in: sheet))
        await sheet.work?.value
        #expect(try String(contentsOf: left.appendingPathComponent(ordinary), encoding: .utf8) == "personal")
        #expect(!FileManager.default.fileExists(atPath: left.appendingPathComponent(artifact.lastPathComponent).path))
        #expect(try String(contentsOf: artifact, encoding: .utf8) == (afterExchange ? "RIGHT" : "LEFT"))
        #expect(!sheet.panel.isVisible)
    }

    @Test func implicitParentFeedbackAndComparisonLocation() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let src = f.right.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: false)
        let file = src.appendingPathComponent("same")
        try Data("test".utf8).write(to: file)
        let preview = try await FolderSyncNode.compare(left: f.left, right: f.right)
        var selection = FolderSyncSelection()
        for entry in preview.entries {
            if entry.id == "docs/same" { selection.check(entry, true) }
            if entry.id == f.name { selection.choose(.leftToRight, for: entry) }
        }
        let review = try #require(selection.review(in: preview))
        let receipt = try await FolderSyncNode.execute(preview, selections: review.directions,
                                                       confirmed: true, replaceExisting: true) { event in
            if event.completed == 2 {
                do { try Data().write(to: src.appendingPathComponent("extra")) }
                catch { Issue.record(error) }
            }
        }
        let feedback = FolderSyncFeedback.result(receipt, copied: "8", review: review)
        #expect(feedback.summary.contains(L10n.f("folderSync.result", 2, 0, 0, "8")))
        #expect(feedback.summary.contains(SyncText.get("sync.directoryWarnings", 1)))
        #expect(feedback.details.contains(SyncText.get("sync.parentWarning", "docs")))
        #expect(feedback.details.contains(L10n.t("folderSync.toLeft") + " · " + f.left.appendingPathComponent("docs").path))
        try #require(chmod(file.path, 0) == 0)
        defer { _ = chmod(file.path, 0o600) }
        let sheet = try #require(FolderSyncSheet(grid: f.grid))
        try send(button("compare", in: sheet))
        await sheet.work?.value
        let root = try #require(sheet.panel.contentView)
        let textViews = root.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }
        let text = try #require(textViews.first)
        let location = L10n.t("folderSync.right") + " · docs/same"
        #expect(text.string.contains(location))
        let expand = try button("displayResult", in: sheet)
        expand.state = .on
        try send(expand)
        #expect(text.string.components(separatedBy: location).count == 3)
    }
}
