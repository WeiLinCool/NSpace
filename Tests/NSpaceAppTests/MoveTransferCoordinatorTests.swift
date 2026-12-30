import AppKit
import LocalOps
import NSpaceContracts
import NSpaceKernel
import Testing
import Transfer
@testable import NSpaceApp

private struct MoveDecision: ConflictArbiter {
    let decision: ConflictDecision
    func arbitrate(operation id: UUID, conflicts: [FileConflict]) async -> [URL: ConflictDecision]? {
        Dictionary(uniqueKeysWithValues: conflicts.map { ($0.source, decision) })
    }
}

/// 真实内核与撤销栈，替身只在本例私有目录搬合成文件，确定性制造部分失败、跳过、阻塞及取消。
private actor MoveStub: OperationNode {
    var skip: Set<URL> = []
    var fail: Set<URL> = []
    var cancel = false
    var cancelAfterFirst = false
    var gate: AsyncStream<Void>?
    private(set) var calls: [UUID] = []

    func configure(skip: Set<URL> = [], fail: Set<URL> = [], cancel: Bool = false, cancelAfterFirst: Bool = false,
                   gate: AsyncStream<Void>? = nil) {
        self.skip = skip
        self.fail = fail
        self.cancel = cancel
        self.cancelAfterFirst = cancelAfterFirst
        self.gate = gate
    }

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        calls.append(context.operationID)
        if let gate { for await _ in gate { break } }
        if cancel { throw CancellationError() }
        let directory = try #require(spec.destination)
        var done: [TransferredItem] = []
        var failures: [OperationFailure] = []
        var skipped: [URL] = []
        var interrupted = false
        for source in spec.sources {
            if cancelAfterFirst && !done.isEmpty { interrupted = true; break }
            if skip.contains(source) { skipped.append(source); continue }
            if fail.contains(source) {
                failures.append(.init(url: source, errorClass: .external, message: "test failure"))
                continue
            }
            try spec.validateSource?(source)
            var target = directory.appendingPathComponent(spec.newName ?? source.lastPathComponent)
            if FileManager.default.fileExists(atPath: target.path) {
                target = directory.appendingPathComponent(keepBothName(for: source, in: directory))
            }
            if spec.kind == .move {
                try FileManager.default.moveItem(at: source, to: target)
            } else {
                try FileManager.default.copyItem(at: source, to: target)
            }
            done.append(.init(source: source, destination: target))
        }
        return OperationReceipt(id: context.operationID, filesDone: done.count, bytesDone: 0, duration: 0,
                                createdURLs: done.map(\.destination), failures: failures,
                                transferredItems: done, skippedSources: skipped, wasCancelled: interrupted)
    }
}

@MainActor
private final class MoveReveal: FileRevealTarget {
    var folder: URL?
    func prepareReveal(_ url: URL, rename: Bool, focus: Bool) {
        #expect(rename && focus)
        folder = url
    }
    func takePendingReveal() -> (url: URL, rename: Bool)? { nil }
}

@MainActor
private struct MoveFixture {
    let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-move-\(UUID())", isDirectory: true)
    let kernel = OperationKernel()
    let node = MoveStub()
    private let board = NSPasteboard(name: .init("nspace-uitest-move-\(UUID())"))
    let grid: PaneGridController
    let coordinator: FileOpsCoordinator
    var manager: UndoManager { coordinator.undoManager }

    init(real: Bool = false) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        grid = PaneGridController(initialDirectory: root)
        coordinator = FileOpsCoordinator(kernel: kernel, grid: grid, pasteboard: board)
        for name in ["in", "out", "other"] {
            try FileManager.default.createDirectory(at: url(name), withIntermediateDirectories: false)
        }
        if real {
            await kernel.register(TransferNode(), for: [.move, .copy])
            await kernel.setArbiter(MoveDecision(decision: .keepBoth))
        } else {
            await kernel.register(node, for: [.move, .copy])
        }
    }

    func clean() throws {
        board.releaseGlobally()
        try FileManager.default.removeItem(at: root)
    }

    // 只检查未显示窗口的实际文本，不载入文件列表或目录监听。
    func host() -> NSWindow {
        _ = NSApplication.shared
        grid.view = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let window = NSWindow(contentViewController: grid)
        window.isReleasedWhenClosed = false
        return window
    }
    var toasts: [String] {
        grid.view.subviews.compactMap { $0 as? NSVisualEffectView }
            .flatMap(\.subviews).compactMap { ($0 as? NSTextField)?.stringValue }
    }
    func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }
    func moveIntoNewFolder(_ paths: [String]) async throws -> URL {
        await kernel.register(LocalOpsNode(), for: [.newFolder])
        let reveal = MoveReveal()
        coordinator.newFolderWithSelection(paths.map(url), in: url("out"), revealIn: reveal)
        try await waitFor { reveal.folder != nil }
        return try #require(reveal.folder)
    }
    func url(_ path: String) -> URL { root.appendingPathComponent(path) }
    func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: url(path), options: .atomic)
    }
    func read(_ path: String) throws -> String? {
        guard FileManager.default.fileExists(atPath: url(path).path) else { return nil }
        return try String(contentsOf: url(path), encoding: .utf8)
    }
    func transfer(_ paths: [String], into dir: String = "out", move: Bool = true) async -> Bool {
        await withCheckedContinuation { completion in
            coordinator.transfer(urls: paths.map(url), into: url(dir), move: move) {
                completion.resume(returning: $0)
            }
        }
    }
    func undo() async {
        manager.undo()
        await coordinator.moveReplay?.value
    }
    func redo() async {
        manager.redo()
        await coordinator.moveReplay?.value
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct MoveTransferCoordinatorTests {
    @Test func folderCreationCannotAdoptASameNameReplacement() async throws {
        let f = try await MoveFixture(real: true)
        defer { try? f.clean() }
        await f.kernel.register(LocalOpsNode(), for: [.newFolder])
        try f.write("in/a", "FIRST")
        try f.write("in/b", "SECOND")
        let reveal = MoveReveal()
        f.coordinator.newFolderWithSelection([f.url("in/a"), f.url("in/b")], in: f.url("out"), revealIn: reveal)
        // 主线程尚未交还给建目录的异步完成回调。
        try f.write("in/a", "REPLACED")
        try await f.waitFor { reveal.folder != nil }
        let folder = try #require(reveal.folder)
        #expect(try f.read("in/a") == "REPLACED")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["b"])
        #expect(f.manager.canUndo)
        await f.undo()
        #expect(try f.read("in/b") == "SECOND")
        #expect(try f.read("in/a") == "REPLACED")
    }

    @Test(arguments: [false, true])
    func folderMoveUsesActualNamesAndShowsSkipOrCancellation(cancel: Bool) async throws {
        let f = try await MoveFixture()
        let host = f.host()
        defer { host.close(); try? f.clean() }
        try f.write("in/a", "FIRST")
        try f.write("other/a", "SECOND")
        try f.write("in/stay", "STAY")
        await f.node.configure(skip: [f.url("in/stay")], cancelAfterFirst: cancel)
        let folder = try await f.moveIntoNewFolder(["in/a", "other/a", "in/stay"])
        let id = try #require(await f.node.calls.first)
        let receipt = try #require(await f.kernel.receipt(id))
        let summary = TransferFeedback(receipt: receipt, requested: 3)
        #expect(summary.completed == (cancel ? 1 : 2))
        #expect(summary.skipped == (cancel ? 0 : 1))
        #expect(summary.failed == 0 && summary.wasCancelled == cancel)
        #expect(f.toasts == [summary.message(move: true)])
        #expect(try f.read("in/stay") == "STAY")
        let second = folder.appendingPathComponent("a 2")
        #expect(FileManager.default.fileExists(atPath: second.path) == !cancel)
        #expect(f.manager.undoCount == 1)
        await f.undo()
        #expect(try f.read("in/a") == "FIRST")
        #expect(try f.read("other/a") == "SECOND")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        await f.redo()
        #expect(try String(contentsOf: folder.appendingPathComponent("a"), encoding: .utf8) == "FIRST")
        if !cancel { #expect(try String(contentsOf: second, encoding: .utf8) == "SECOND") }
        #expect(!host.isVisible)
    }

    @Test(arguments: [false, true])
    func failureBeforeCancellationUsesOneProgressMessage(newFolder: Bool) async throws {
        let f = try await MoveFixture()
        let host = f.host()
        var shows = 0
        let progress = ProgressWindowController { _ in shows += 1 }
        defer { progress.window?.close(); host.close(); try? f.clean() }
        progress.start(kernel: f.kernel)
        let inputs = ["in/denied", "in/skip", "in/done", "in/cancel"]
        for name in inputs { try f.write(name, name) }
        await f.node.configure(skip: [f.url("in/skip")], fail: [f.url("in/denied")], cancelAfterFirst: true)
        if newFolder {
            _ = try await f.moveIntoNewFolder(inputs)
        } else {
            #expect(await !f.transfer(inputs))
        }
        try await f.waitFor { shows == 1 }
        let id = try #require(await f.node.calls.first)
        let receipt = try #require(await f.kernel.receipt(id))
        let result = TransferFeedback(receipt: receipt, requested: inputs.count)
        #expect(result.completed == 1 && result.skipped == 1 && result.failed == 1 && result.wasCancelled)
        func labels(_ view: NSView) -> [String] {
            if let field = view as? NSTextField { return [field.stringValue] }
            return view.subviews.flatMap { labels($0) }
        }
        let text = labels(try #require(progress.window?.contentView)).joined(separator: "\n")
        #expect(text.contains(ProgressText.counts(receipt)))
        #expect(text.contains(L10n.t("progress.cancelled")))
        #expect(text.contains("denied") && text.contains("test failure"))
        #expect(text.contains(ProgressText.get("recover.transfer")))
        #expect(f.toasts.isEmpty && shows == 1)
        #expect(try f.read("in/done") == nil)
        await f.undo()
        for name in inputs { #expect(try f.read(name) == name) }
        #expect(f.manager.canRedo && !f.manager.canUndo)
    }

    @Test(arguments: [false, true])
    func failureWithoutReceiptStaysInProgressButOtherFeedbackRemainsVisible(localConflict: Bool) async throws {
        struct Denied: OperationNode {
            func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        let f = try await MoveFixture()
        let host = f.host()
        var shows = 0
        let progress = ProgressWindowController { _ in shows += 1 }
        defer { progress.window?.close(); host.close(); try? f.clean() }
        progress.start(kernel: f.kernel)
        try f.write("in/a", "A")
        await f.kernel.register(Denied(), for: [.copy])
        #expect(await !f.transfer(["in/a"], move: false))
        try await f.waitFor { shows == 1 }
        #expect(f.toasts.isEmpty)
        await f.node.configure(cancel: true)
        #expect(await !f.transfer(["in/a"]))
        #expect(f.toasts == [L10n.t("progress.cancelled")])
        await f.node.configure()
        try #require(await f.transfer(["in/a"]))
        #expect(f.toasts == [L10n.f("toast.movedN", 1)])
        if localConflict {
            try f.write("in/a", "OCCUPIED")
        } else {
            await f.kernel.register(Denied(), for: [.move])
        }
        await f.undo()
        if localConflict {
            #expect(f.toasts == [TransferFeedback.text("transfer.moveIncomplete", 0, 1)])
            #expect(try f.read("in/a") == "OCCUPIED")
            #expect(shows == 1)
        } else {
            try await f.waitFor { shows == 2 }
            #expect(!f.toasts.contains(TransferFeedback.text("transfer.moveIncomplete", 0, 1)))
            #expect(try f.read("in/a") == nil)
        }
        #expect(try f.read("out/a") == "A")
    }

    @Test(arguments: [false, true])
    func keepBothRestoresOriginalNameAndSecondUndoDoesNotRedo(real: Bool) async throws {
        let f = try await MoveFixture(real: real)
        defer { try? f.clean() }
        try f.write("in/a", "NEW")
        try f.write("out/a", "OLD")
        try f.write("in/a 2", "NEIGHBOR")
        try #require(await f.transfer(["in/a"]))
        #expect(try f.read("out/a") == "OLD")
        #expect(try f.read("out/a 2") == "NEW")
        #expect(try f.read("in/a") == nil)
        #expect(f.manager.undoCount == 1)
        await f.undo()
        #expect(try f.read("in/a") == "NEW")
        #expect(try f.read("in/a 2") == "NEIGHBOR")
        #expect(try f.read("out/a 2") == nil)
        #expect(try f.read("out/a") == "OLD")
        #expect(!f.manager.canUndo && f.manager.canRedo)
        await f.undo()
        #expect(try f.read("in/a") == "NEW")
        #expect(f.manager.redoCount == 1)
        await f.redo()
        #expect(try f.read("in/a") == nil)
        #expect(try f.read("out/a 2") == "NEW")
        #expect(try f.read("out/a") == "OLD")
        #expect(f.manager.canUndo && !f.manager.canRedo)
        await f.undo()
        #expect(try f.read("in/a") == "NEW")
    }

    @Test(arguments: [true, false])
    func partialFailureOrSkipOnlyReplaysSuccessfulItems(failure: Bool) async throws {
        let f = try await MoveFixture()
        defer { try? f.clean() }
        try f.write("in/a", "SKIP")
        try f.write("in/b", "MOVE")
        try f.write("out/a", "OLD")
        let a = f.url("in/a")
        await f.node.configure(skip: failure ? [] : [a], fail: failure ? [a] : [])
        #expect(await !f.transfer(["in/a", "in/b"]))
        let id = try #require(await f.node.calls.first)
        let projection = try #require(await f.kernel.projection(id))
        let receipt = try #require(await f.kernel.receipt(id))
        #expect((projection.state == .completed) == !failure)
        let target = f.url("out").standardizedFileURL.appendingPathComponent("b")
        #expect(receipt.transferredItems == [.init(source: f.url("in/b"), destination: target)])
        #expect(receipt.failures.map(\.url) == (failure ? [a] : []))
        #expect(receipt.skippedSources == (failure ? [] : [a]))
        let feedback = TransferFeedback(receipt: receipt, requested: 2)
        #expect(feedback.completed == 1 && feedback.failed == (failure ? 1 : 0))
        #expect(feedback.skipped == (failure ? 0 : 1))
        #expect(f.manager.undoCount == 1)
        await f.undo()
        #expect(try f.read("in/b") == "MOVE")
        #expect(try f.read("out/b") == nil)
        await f.redo()
        #expect(try f.read("out/b") == "MOVE")
        #expect(try f.read("in/a") == "SKIP")
        #expect(try f.read("out/a") == "OLD")
    }

    @Test(arguments: [false, true])
    func zeroLandingsAndCancellationLeaveHistoryEmpty(move: Bool) async throws {
        let f = try await MoveFixture()
        defer { try? f.clean() }
        try f.write("in/a", "A")
        await f.node.configure(skip: [f.url("in/a")])
        #expect(await !f.transfer(["in/a"], move: move))
        let id = try #require(await f.node.calls.first)
        let receipt = try #require(await f.kernel.receipt(id))
        let result = TransferFeedback(receipt: receipt, requested: 1)
        #expect(result.completed == 0 && result.skipped == 1 && result.failed == 0)
        #expect(!f.manager.canUndo && !f.manager.canRedo)
        await f.node.configure(cancel: true)
        #expect(await !f.transfer(["in/a"], move: move))
        #expect(!f.manager.canUndo && !f.manager.canRedo)
        #expect(try f.read("in/a") == "A")
        #expect(try f.read("out/a") == nil)
    }

    @Test func cancelledAfterOneLandingKeepsOnlyThatMoveUndoable() async throws {
        let f = try await MoveFixture()
        defer { try? f.clean() }
        try f.write("in/a", "A")
        try f.write("in/b", "B")
        await f.node.configure(cancelAfterFirst: true)
        #expect(await !f.transfer(["in/a", "in/b"]))
        let id = try #require(await f.node.calls.first)
        #expect(await f.kernel.projection(id)?.state == .cancelled)
        let receipt = try #require(await f.kernel.receipt(id))
        let result = TransferFeedback(receipt: receipt, requested: 2)
        #expect(result.wasCancelled && result.completed == 1 && result.failed == 0 && result.skipped == 0)
        #expect(result.message(move: true).hasPrefix(L10n.t("progress.cancelled")))
        await f.undo()
        #expect(try f.read("in/a") == "A")
        #expect(try f.read("in/b") == "B")
        await f.redo()
        #expect(try f.read("out/a") == "A")
        #expect(try f.read("out/b") == nil)
        #expect(try f.read("in/b") == "B")
    }

    @Test func rapidUndoRedoAndChainedMovesStaySeparate() async throws {
        let f = try await MoveFixture()
        defer { try? f.clean() }
        try f.write("in/a", "A")
        try #require(await f.transfer(["in/a"]))
        try #require(await f.transfer(["out/a"], into: "other"))
        try #require(f.manager.undoCount == 2)
        f.manager.undo()
        f.manager.undo()
        await f.coordinator.moveReplay?.value
        #expect(try f.read("in/a") == "A")
        #expect(f.manager.redoCount == 2)
        f.manager.redo()
        f.manager.redo()
        await f.coordinator.moveReplay?.value
        #expect(try f.read("other/a") == "A")
        f.manager.undo()
        f.manager.redo()
        await f.coordinator.moveReplay?.value
        #expect(try f.read("other/a") == "A")
        #expect(f.manager.undoCount == 2 && !f.manager.canRedo)
    }

    @Test func realTransferCountsEmptyFolderAndOnlyUndoesItsSuccessfulMove() async throws {
        let f = try await MoveFixture(real: true)
        defer { try? f.clean() }
        await f.kernel.setArbiter(MoveDecision(decision: .skip))
        try f.write("in/a", "A")
        try f.write("out/a", "OLD")
        try FileManager.default.createDirectory(at: f.url("in/empty"), withIntermediateDirectories: false)
        let events = await f.kernel.projections()
        #expect(await !f.transfer(["in/a", "in/missing", "in/empty"]))
        var receipt: OperationReceipt?
        for await p in events where p.state.isTerminal {
            guard case .failed = p.state else { Issue.record("missing source must fail"); return }
            receipt = await f.kernel.receipt(p.id)
            break
        }
        let actual = try #require(receipt)
        #expect(actual.filesDone == 0)
        let summary = TransferFeedback(receipt: actual, requested: 3)
        #expect(summary.completed == 1 && summary.skipped == 1 && summary.failed == 1)
        #expect(actual.skippedSources == [f.url("in/a")])
        #expect(actual.failures.map(\.url) == [f.url("in/missing")])
        #expect(FileManager.default.fileExists(atPath: f.url("out/empty").path))
        await f.undo()
        #expect(FileManager.default.fileExists(atPath: f.url("in/empty").path))
        #expect(!FileManager.default.fileExists(atPath: f.url("out/empty").path))
        #expect(try f.read("in/a") == "A")
        #expect(try f.read("out/a") == "OLD")
        #expect(f.manager.canRedo && !f.manager.canUndo)
        #expect(await !f.transfer(["in/a"]))
        #expect(f.manager.canRedo && !f.manager.canUndo)
    }

    @Test func cancelledUndoDoesNotLeaveAnEmptyRedoOrTouchAnEarlierCommand() async throws {
        let f = try await MoveFixture()
        defer { try? f.clean() }
        try f.write("in/a", "A")
        var earlierUndone = false
        f.manager.registerUndo(withTarget: f.coordinator) { _ in earlierUndone = true }
        try #require(await f.transfer(["in/a"]))
        await f.node.configure(cancel: true)
        await f.undo()
        #expect(try f.read("out/a") == "A")
        #expect(try f.read("in/a") == nil)
        #expect(!earlierUndone && f.manager.canUndo && !f.manager.canRedo)
        f.manager.undo()
        #expect(earlierUndone)
    }

    @Test func mergedDirectoryIsNeverMovedBackWithPreexistingContents() async throws {
        let f = try await MoveFixture(real: true)
        defer { try? f.clean() }
        await f.kernel.setArbiter(MoveDecision(decision: .mergeFolders))
        for dir in ["in/docs", "out/docs"] {
            try FileManager.default.createDirectory(at: f.url(dir), withIntermediateDirectories: false)
        }
        try f.write("in/docs/new", "NEW")
        try f.write("out/docs/old", "OLD")
        try f.write("in/a", "A")
        try #require(await f.transfer(["in/docs", "in/a"]))
        await f.undo()
        #expect(try f.read("in/a") == "A")
        #expect(try f.read("out/docs/old") == "OLD")
        #expect(try f.read("out/docs/new") == "NEW")
        #expect(!FileManager.default.fileExists(atPath: f.url("in/docs").path))
    }

    @Test func freshMoveClearsRedoEvenIfPreviousUndoWasDelayed() async throws {
        let f = try await MoveFixture()
        defer { try? f.clean() }
        try f.write("in/a", "A")
        try f.write("in/b", "B")
        try #require(await f.transfer(["in/a"]))
        let (gate, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        await f.node.configure(gate: gate)
        let events = await f.kernel.projections()
        f.manager.undo()
        #expect(f.manager.canRedo)
        for await p in events where p.state == .pending { break }
        let operation = Task { await f.transfer(["in/b"]) }
        resume.finish()
        try #require(await operation.value)
        await f.coordinator.moveReplay?.value
        #expect(!f.manager.canRedo && f.manager.undoCount == 1)
        #expect(try f.read("in/a") == "A")
        #expect(try f.read("out/b") == "B")
        await f.undo()
        #expect(try f.read("in/b") == "B")
    }

    @Test func queuedForwardMoveRejectsSameNameReplacement() async throws {
        let f = try await MoveFixture()
        defer { try? f.clean() }
        try f.write("in/a", "A")
        let (gate, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        await f.node.configure(gate: gate)
        let events = await f.kernel.projections()
        let operation = Task { await f.transfer(["in/a"]) }
        for await p in events where p.state == .pending { break }
        try f.write("in/a", "REPLACED")
        resume.finish()
        #expect(await !operation.value)
        #expect(!f.manager.canUndo)
        #expect(try f.read("in/a") == "REPLACED")
        #expect(try f.read("out/a") == nil)
    }

    @Test func queuedReplacementRejectsMoveAndRemovesOnlyItsOwnRedo() async throws {
        let f = try await MoveFixture()
        defer { try? f.clean() }
        try f.write("in/a", "A")
        try f.write("in/b", "B")
        try #require(await f.transfer(["in/a"]))
        try #require(await f.transfer(["in/b"]))
        let (gate, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        await f.node.configure(gate: gate)
        let events = await f.kernel.projections()
        f.manager.undo()
        for await p in events where p.state == .pending { break }
        try f.write("out/b", "REPLACED")
        resume.finish()
        await f.coordinator.moveReplay?.value
        #expect(!f.manager.canRedo && f.manager.undoCount == 1)
        #expect(try f.read("out/b") == "REPLACED")
        #expect(try f.read("in/b") == nil)
        await f.undo()
        #expect(try f.read("in/a") == "A")
    }

    @Test func multiParentOneStepAndConflictDoesNotOverwrite() async throws {
        let f = try await MoveFixture()
        defer { try? f.clean() }
        try f.write("in/a", "A")
        try f.write("other/a", "B")
        try #require(await f.transfer(["in/a", "other/a"]))
        #expect(f.manager.undoCount == 1)
        try f.write("in/a", "OCCUPIED")
        await f.undo()
        #expect(try f.read("in/a") == "OCCUPIED")
        #expect(try f.read("out/a") == "A")
        #expect(try f.read("other/a") == "B")
        #expect(f.manager.redoCount == 1)
        await f.redo()
        #expect(try f.read("out/a 2") == "B")
        #expect(try f.read("in/a") == "OCCUPIED")
        try f.write("out/a 2", "REPLACED")
        await f.undo()
        #expect(!f.manager.canRedo && !f.manager.canUndo)
        #expect(try f.read("out/a 2") == "REPLACED")
        #expect(try f.read("other/a") == nil)
    }
}
