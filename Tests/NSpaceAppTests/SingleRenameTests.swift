import AppKit
import LocalOps
import NSpaceContracts
@testable import NSpaceKernel
import Testing
@testable import NSpaceApp

private struct RenameGate: OperationNode {
    let gate: AsyncStream<Void>

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        for await _ in gate { break }
        return OperationReceipt(id: context.operationID, filesDone: 0, bytesDone: 0, duration: 0)
    }
}

/// 让真实改名完成，再在协调器拿到回执之前把落点换走。
private struct SwapAfterRename: OperationNode {
    let parked: URL

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        let receipt = try await LocalOpsNode().execute(spec, context: context)
        let output = try #require(receipt.createdURLs.first)
        try FileManager.default.moveItem(at: output, to: parked)
        try Data("new".utf8).write(to: output)
        return receipt
    }
}

@MainActor
private struct RenameFixture {
    let root: URL
    let note: URL
    let edited: URL
    let parked: URL
    let original: DirectoryEntryID
    let kernel = OperationKernel()
    let grid: PaneGridController
    let window: NSWindow
    let ops: FileOpsCoordinator
    var history: UndoManager { ops.undoManager }

    init() async throws {
        _ = NSApplication.shared
        root = URL.temporaryDirectory.appending(path: "nspace-uitest-rename-\(UUID())", directoryHint: .isDirectory)
        note = root.appendingPathComponent("note.txt")
        edited = root.appendingPathComponent("edited.txt")
        parked = root.appendingPathComponent("parked.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("old".utf8).write(to: note)
        original = try #require(DirectoryEntryID(note))
        await kernel.register(LocalOpsNode(), for: [.rename])
        grid = PaneGridController(initialDirectory: root)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 400),
                          styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        grid.view = NSView(frame: window.contentView!.bounds)
        window.contentView = grid.view
        ops = FileOpsCoordinator(kernel: kernel, grid: grid)
    }

    func close() {
        #expect(!window.isVisible)
        window.close()
        try? FileManager.default.removeItem(at: root)
    }

    func replace(_ url: URL) throws -> DirectoryEntryID {
        try FileManager.default.moveItem(at: url, to: parked)
        try Data("new".utf8).write(to: url)
        let replacement = try #require(DirectoryEntryID(url))
        try #require(replacement != original)
        return replacement
    }

    func check(_ url: URL, _ id: DirectoryEntryID, _ text: String) throws {
        #expect(DirectoryEntryID(url) == id)
        #expect(try Data(contentsOf: url) == Data(text.utf8))
    }

    func submit(_ name: String) async -> Bool {
        await withCheckedContinuation { continuation in
            ops.rename(note, to: name) { continuation.resume(returning: $0) }
        }
    }

    func holdQueue() async -> AsyncStream<Void>.Continuation {
        let (gate, release) = AsyncStream<Void>.makeStream()
        await kernel.register(RenameGate(gate: gate), for: [.duplicate])
        await kernel.submit(.init(kind: .duplicate, sources: []))
        return release
    }

    func rename() async throws {
        let ok = await submit(edited.lastPathComponent)
        try #require(ok && history.canUndo)
        try check(edited, original, "old")
        #expect(DirectoryEntryID(note) == nil)
    }

    func shows(_ key: String) -> Bool {
        grid.view.subviews.compactMap { $0 as? NSVisualEffectView }
            .flatMap(\.subviews).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue == L10n.t(key) }
    }

    func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct SingleRenameTests {
    @Test(arguments: [PaneViewMode.list, .icons, .columns], [false, true])
    func commitFromEditor(mode: PaneViewMode, replace: Bool) async throws {
        let f = try await RenameFixture()
        defer { f.close() }
        let model = DirectoryViewModel(directory: f.root)
        model.suspend()
        let pane: any FilePaneContent
        switch mode {
        case .list: pane = FileListViewController(model: model)
        case .icons: pane = FileIconGridViewController(model: model)
        case .columns: pane = FileColumnViewController(model: model)
        }
        defer { model.stopWatching(); (pane as? FileColumnViewController)?.suspend() }
        pane.coordinator = f.ops
        pane.view.frame = f.grid.view.bounds
        f.grid.view.addSubview(pane.view)
        if let columns = pane as? FileColumnViewController {
            columns.showDirectory(f.root)
            try await f.wait { columns.uiTestFocusedColumnItemURLs.count == 1 }
        } else {
            model.reload()
            try await f.wait { model.items.count == 1 }
        }
        pane.view.layoutSubtreeIfNeeded()
        (pane as? FileListViewController)?.select(urls: [f.note])
        (pane as? FileIconGridViewController)?.select(urls: [f.note])
        (pane as? FileColumnViewController)?.select(urls: [f.note])
        try #require(pane.selectedURLs.map(\.lastPathComponent) == ["note.txt"])
        pane.renameSelection()
        let editor = try #require(f.window.firstResponder as? NSTextView)
        let field = try #require((editor.delegate as AnyObject?) as? InlineRenameField)
        try #require(editor.selectedRange == NSRange(location: 0, length: 4))
        editor.insertText("edited", replacementRange: editor.selectedRange)
        try #require(editor.string == "edited.txt")
        let replacement = replace ? try f.replace(f.note) : nil
        #expect(field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try await f.wait { !pane.isEditingName }
        #expect(await f.kernel.retainedRunCount == (replace ? 0 : 1))
        if let replacement {
            #expect(!f.history.canUndo)
            #expect(DirectoryEntryID(f.edited) == nil)
            try f.check(f.parked, f.original, "old")
            try f.check(f.note, replacement, "new")
            let feedback = f.shows("rename.sourceChanged")
            #expect(feedback)
        } else {
            #expect(f.history.canUndo)
            #expect(DirectoryEntryID(f.note) == nil)
            try f.check(f.edited, f.original, "old")
        }
    }

    @Test(arguments: [false, true])
    func substitutionWhileQueued(undo: Bool) async throws {
        let f = try await RenameFixture()
        defer { f.close() }
        if undo { try await f.rename() }
        let release = await f.holdQueue()
        defer { release.finish() }
        let changes = await f.kernel.projections()
        var completed: Bool?
        if undo { f.history.undo() }
        else { f.ops.rename(f.note, to: "edited.txt") { completed = $0 } }
        let current = undo ? f.edited : f.note
        var replacement: DirectoryEntryID?
        for await update in changes where update.kind == .rename {
            if update.state == .pending {
                replacement = try f.replace(current)
                release.finish()
            } else if replacement != nil, update.state.isTerminal {
                #expect(update.state == .failed(message: L10n.t("rename.sourceChanged"), errorClass: .external))
                break
            }
        }
        try f.check(f.parked, f.original, "old")
        try f.check(current, #require(replacement), "new")
        #expect(DirectoryEntryID(undo ? f.note : f.edited) == nil)
        try await f.wait { f.shows("rename.sourceChanged") }
        if !undo { #expect(completed == false) }
        #expect(!f.history.canUndo && !f.history.canRedo)
    }

    @Test func undoRedoPreserveIdentity() async throws {
        let f = try await RenameFixture()
        defer { f.close() }
        try await f.rename()
        f.history.undo()
        try await f.wait { DirectoryEntryID(f.note) != nil && f.history.canRedo }
        try f.check(f.note, f.original, "old")
        #expect(DirectoryEntryID(f.edited) == nil)
        f.history.redo()
        try await f.wait { DirectoryEntryID(f.edited) != nil && f.history.canUndo }
        try f.check(f.edited, f.original, "old")
        #expect(DirectoryEntryID(f.note) == nil)
    }

    @Test(arguments: [false, true])
    func historyRejectsSubstitution(redo: Bool) async throws {
        let f = try await RenameFixture()
        defer { f.close() }
        try await f.rename()
        if redo {
            f.history.undo()
            try await f.wait { DirectoryEntryID(f.note) != nil && f.history.canRedo }
        }
        let current = redo ? f.note : f.edited
        let before = await f.kernel.retainedRunCount
        let replacement = try f.replace(current)
        if redo { f.history.redo() } else { f.history.undo() }
        try await f.wait { f.shows("rename.sourceChanged") || DirectoryEntryID(current) == nil }
        #expect(await f.kernel.retainedRunCount == before)
        let feedback = f.shows("rename.sourceChanged")
        #expect(feedback)
        #expect(!f.history.canUndo && !f.history.canRedo)
        #expect(DirectoryEntryID(redo ? f.edited : f.note) == nil)
        try f.check(f.parked, f.original, "old")
        try f.check(current, replacement, "new")
    }

    @Test func occupiedOldNameCannotBeOverwritten() async throws {
        let f = try await RenameFixture()
        defer { f.close() }
        try await f.rename()
        try Data("new".utf8).write(to: f.note)
        let other = try #require(DirectoryEntryID(f.note))
        f.history.undo()
        try await f.wait { f.shows("rename.failed") }
        #expect(!f.history.canUndo && !f.history.canRedo)
        try f.check(f.note, other, "new")
        try f.check(f.edited, f.original, "old")
    }

    @Test(arguments: [false, true])
    func cancelledUndoKeepsEarlierHistory(immediateRedo: Bool) async throws {
        let f = try await RenameFixture()
        defer { f.close() }
        f.history.groupsByEvent = false
        f.history.beginUndoGrouping()
        f.history.registerUndo(withTarget: f.grid) { _ in }
        f.history.setActionName("Earlier")
        f.history.endUndoGrouping()
        f.history.beginUndoGrouping()
        let ok = await f.submit("edited.txt")
        f.history.endUndoGrouping()
        try #require(ok)
        let release = await f.holdQueue()
        defer { release.finish() }
        let changes = await f.kernel.projections()
        f.history.undo()
        for await update in changes where update.kind == .rename && update.state == .pending {
            if immediateRedo { f.history.redo() }
            await f.kernel.cancel(update.id)
            break
        }
        release.finish()
        try await f.wait { f.shows("rename.failed") }
        #expect(f.history.undoActionName == "Earlier")
        #expect(!f.history.canRedo)
        #expect(DirectoryEntryID(f.note) == nil)
        try f.check(f.edited, f.original, "old")
    }

    @Test func receiptCannotAuthorizeAnotherItem() async throws {
        let f = try await RenameFixture()
        defer { f.close() }
        await f.kernel.register(SwapAfterRename(parked: f.parked), for: [.rename])
        let success = await f.submit("edited.txt")
        #expect(!success && !f.history.canUndo)
        let feedback = f.shows("rename.sourceChanged")
        #expect(feedback)
        let other = try #require(DirectoryEntryID(f.edited))
        #expect(other != f.original)
        try f.check(f.parked, f.original, "old")
        try f.check(f.edited, other, "new")
    }

    @Test func caseOnlyRenameAndUndo() async throws {
        let f = try await RenameFixture()
        defer { f.close() }
        let ok = await f.submit("Note.txt")
        try #require(ok)
        let dst = f.root.appendingPathComponent("Note.txt")
        try f.check(dst, f.original, "old")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path) == ["Note.txt"])
        f.history.undo()
        try await f.wait { (try? FileManager.default.contentsOfDirectory(atPath: f.root.path)) == ["note.txt"] }
        try f.check(f.note, f.original, "old")
    }
}
