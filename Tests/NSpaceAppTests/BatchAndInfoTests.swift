import AppKit
import BatchRename
import NSpaceContracts
import NSpaceKernel
import Testing
@testable import NSpaceApp

private struct BatchQueueGate: OperationNode {
    let gate: AsyncStream<Void>

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        for await _ in gate { break }
        return OperationReceipt(id: context.operationID, filesDone: 0, bytesDone: 0, duration: 0)
    }
}

/// 保留 AppKit 的 sheet 及完成闭包，但不把任何窗口送上屏幕。
@MainActor
private final class RenameHostWindow: NSWindow, FileRevealTarget {
    private(set) var capturedSheet: NSWindow?
    private(set) var sheetCount = 0
    private(set) var revealed: [URL] = []
    private var completion: ((NSApplication.ModalResponse) -> Void)?

    func prepareReveal(_ url: URL, rename: Bool, focus: Bool) {
        #expect(!rename)
        revealed.append(url)
    }

    func takePendingReveal() -> (url: URL, rename: Bool)? { nil }

    override func beginSheet(_ sheetWindow: NSWindow,
                             completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        sheetCount += 1
        capturedSheet = sheetWindow
        completion = handler
    }

    override func endSheet(_ sheetWindow: NSWindow) {
        guard capturedSheet === sheetWindow else { return }
        capturedSheet = nil
        completion?(.OK)
        completion = nil
    }
}

@MainActor @Suite(.serialized)
struct BatchAndInfoTests {
    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    private func enterPrefix(_ prefix: String, in window: RenameHostWindow) throws
        -> (apply: NSButton, mode: NSSegmentedControl, table: NSTableView) {
        let sheet = try #require(window.capturedSheet)
        #expect(!sheet.isVisible && !window.isVisible)
        let views = descendants(try #require(sheet.contentView))
        let segment = try #require(views.compactMap { $0 as? NSSegmentedControl }.first)
        try #require(segment.target != nil)
        segment.selectedSegment = 1
        try #require(segment.sendAction(segment.action, to: segment.target))
        let input = try #require(views.compactMap { $0 as? NSTextField }.first {
            $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && $0.delegate is BatchRenameSheetController
        })
        input.stringValue = prefix
        input.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: input))
        let apply = try #require(views.compactMap { $0 as? NSButton }.first { $0.action == NSSelectorFromString("applyTapped") })
        try #require(apply.isEnabled && apply.target != nil)
        let table = try #require(views.compactMap { $0 as? NSTableView }.first)
        return (apply, segment, table)
    }

    @Test(arguments: [0, 1])
    func stalePreviewCannotSubmitOrAdoptReplacementOnRuleChange(index: Int) throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-batch-panel-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let files = ["one.txt", "two.txt"].map { root.appendingPathComponent($0) }
        for file in files { try Data("old".utf8).write(to: file) }
        let host = RenameHostWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer {
            if let sheet = host.capturedSheet { host.endSheet(sheet) }
            host.close()
        }
        var submitted = false
        BatchRenameSheetController.present(sources: files, hostWindow: host) { _ in submitted = true }
        let (apply, mode, table) = try enterPrefix("B-", in: host)
        try #require(table.numberOfRows == 2)
        let column = try #require(table.tableColumns.last)
        let shown = (0..<2).map { row in
            (table.delegate?.tableView?(table, viewFor: column, row: row) as? NSTextField)?.stringValue
        }
        #expect(shown == ["B-one.txt", "B-two.txt"])

        let saved = root.appendingPathComponent("saved")
        try fm.moveItem(at: files[index], to: saved)
        try Data("new".utf8).write(to: files[index])
        if index == 1 {
            for segment in [2, 1] {
                mode.selectedSegment = segment
                try #require(mode.sendAction(mode.action, to: mode.target))
                #expect(!apply.isEnabled)
            }
        }
        _ = apply.sendAction(apply.action, to: apply.target)
        #expect(!submitted && !apply.isEnabled)
        let content = try #require(host.capturedSheet?.contentView)
        #expect(descendants(content).contains { ($0 as? NSTextField)?.stringValue == L10n.t("batchRename.sourceChanged") })
        #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == ["one.txt", "saved", "two.txt"])
        #expect(try String(contentsOf: files[index], encoding: .utf8) == "new")
        #expect(try String(contentsOf: files[1 - index], encoding: .utf8) == "old")
        #expect(try String(contentsOf: saved, encoding: .utf8) == "old")
    }

    @Test func twoRenameSheetsRetainTheirOwnTargetsAndCallbacks() throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-two-renames-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let hosts = (0..<2).map { _ in
            RenameHostWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                             styleMask: .titled, backing: .buffered, defer: false)
        }
        defer { hosts.forEach { $0.close() } }
        var submitted: [String] = []
        for (i, window) in hosts.enumerated() {
            window.isReleasedWhenClosed = false
            let file = root.appendingPathComponent("\(i).txt")
            try Data().write(to: file)
            BatchRenameSheetController.present(sources: [file], hostWindow: window) {
                submitted += $0.pairs.map(\.newName)
            }
        }
        for (i, window) in hosts.enumerated() {
            let apply = try enterPrefix("new", in: window).apply
            try #require(apply.sendAction(apply.action, to: apply.target))
            #expect(window.capturedSheet == nil)
            #expect(submitted.count == i + 1)
            #expect(submitted.last?.contains("\(i)") == true)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func queuedBatchAndUndoCheckSecondItem(undo: Bool, replace: Bool) async throws {
        try await checkBatch(direct: false, undo: undo, replace: replace)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func queuedBatchDirectAndUndoCheckSecondItem(undo: Bool, replace: Bool) async throws {
        try await checkBatch(direct: true, undo: undo, replace: replace)
    }

    private func checkBatch(direct: Bool, undo: Bool, replace: Bool) async throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-batch-queue-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let files = ["one.txt", "two.txt"].map { root.appendingPathComponent($0) }
        for file in files { try Data("old".utf8).write(to: file) }
        let host = RenameHostWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        let kernel = OperationKernel()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await kernel.register(BatchQueueGate(gate: gate), for: [.duplicate])
        await kernel.register(BatchRenameNode(), for: [.batchRename])
        let grid = PaneGridController(initialDirectory: root)
        grid.view = NSView()
        let board = NSPasteboard(name: .init("nspace-uitest-batch-\(UUID())"))
        defer { board.releaseGlobally() }
        let change = board.changeCount
        let coordinator = FileOpsCoordinator(kernel: kernel, grid: grid, pasteboard: board)
        let updates = await kernel.projections()
        if !undo { await kernel.submit(.init(kind: .duplicate, sources: [])) }
        if direct {
            let pairs = files.map { RenamePair(source: $0, newName: "B-" + $0.lastPathComponent) }
            coordinator.executeBatchRename(pairs: pairs, revealIn: host)
        } else {
            coordinator.presentBatchRename(urls: files, in: host, revealIn: host)
            let apply = try enterPrefix("B-", in: host).apply
            try #require(apply.sendAction(apply.action, to: apply.target))
        }
        try #require(host.capturedSheet == nil)
        let prefix = undo ? "B-" : ""
        let second = root.appendingPathComponent(prefix + "two.txt")
        let saved = root.appendingPathComponent("saved")
        var waitingForUndo = false
        for await update in updates where update.kind == .batchRename {
            if undo && !waitingForUndo {
                guard update.state.isTerminal else { continue }
                try #require(update.state == .completed)
                let deadline = ContinuousClock.now + .seconds(5)
                while !coordinator.undoManager.canUndo && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                try #require(coordinator.undoManager.canUndo)
                #expect(coordinator.undoManager.undoActionName == L10n.t("undo.batchRename"))
                await kernel.submit(.init(kind: .duplicate, sources: []))
                waitingForUndo = true
                coordinator.undoManager.undo()
                continue
            }
            if update.state == .pending {
                #expect(!coordinator.undoManager.canUndo)
                if replace {
                    try fm.moveItem(at: second, to: saved)
                    try Data("new".utf8).write(to: second)
                }
                release.finish()
            }
            guard update.state.isTerminal else { continue }
            if !replace {
                #expect(update.state == .completed)
                #expect(update.filesDone == 2)
                break
            }
            guard case .failed(_, .external) = update.state else {
                Issue.record("Stale rename must fail, got \(update.state)")
                return
            }
            #expect(update.filesDone == 0)
            #expect(await kernel.receipt(update.id) == nil)
            break
        }
        // 等待已提交的操作完成。重复注册在同一个撤销组里也会产生额外的反向任务。
        let barrier = await kernel.submit(.init(kind: .duplicate, sources: []))
        var batchIDs = Set<UUID>()
        for await update in await kernel.projections() {
            if update.kind == .batchRename { batchIDs.insert(update.id) }
            if update.id == barrier && update.state.isTerminal { break }
        }
        #expect(batchIDs.count == (undo ? 2 : 1))
        let expectedReveals = (undo || !replace ? ["B-one.txt"] : []) + (undo && !replace ? ["one.txt"] : [])
        let deadline = ContinuousClock.now + .seconds(5)
        while host.revealed.count < expectedReveals.count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.revealed.map(\.lastPathComponent) == expectedReveals)
        #expect(host.sheetCount == (direct ? 0 : 1))
        #expect(!host.isVisible && host.capturedSheet == nil)
        #expect(board.changeCount == change)
        if replace { #expect(!coordinator.undoManager.canUndo) }
        let finalPrefix = replace ? prefix : (undo ? "" : "B-")
        let names = [finalPrefix + "one.txt", finalPrefix + "two.txt"] + (replace ? ["saved"] : [])
        #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == names.sorted())
        #expect(try String(contentsOf: root.appendingPathComponent(names[0]), encoding: .utf8) == "old")
        #expect(try String(contentsOf: root.appendingPathComponent(names[1]), encoding: .utf8) == (replace ? "new" : "old"))
        if replace { #expect(try String(contentsOf: saved, encoding: .utf8) == "old") }
    }

    @Test func singleFileOnlyAndCloseCancelsChecksum() async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-info-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file")
        try Data("abc".utf8).write(to: file)
        for targets in [[file], [root], [root, file]] {
            let info = InfoPanelWindowController(urls: targets) { _ in }
            let window = try #require(info.window)
            #expect(!window.isVisible)
            #expect((info.hashButton.window != nil) == (targets == [file]))
            if targets == [file] {
                try #require(info.hashButton.sendAction(info.hashButton.action, to: info.hashButton.target))
                let task = try #require(info.hashTask)
                window.close()
                #expect(task.isCancelled)
                await task.value
            } else {
                window.close()
            }
        }
    }
}
