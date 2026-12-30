import AppKit
import NSpaceContracts
import NSpaceKernel
import Testing
import Transfer
@testable import NSpaceApp

@MainActor
private final class ClipboardFixture {
    let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-clipboard-\(UUID())", isDirectory: true)
    let kernel = OperationKernel()
    let board: NSPasteboard
    private var windows: [NSWindow] = []
    var source: URL { root.appendingPathComponent("a.txt") }
    var target: URL { root.appendingPathComponent("target", isDirectory: true) }
    var result: URL { target.appendingPathComponent("a.txt") }
    let payload = Data("new".utf8)

    init() async throws {
        _ = NSApplication.shared
        board = NSPasteboard(name: NSPasteboard.Name("nspace.uitest.clipboard.\(UUID())"))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try payload.write(to: source)
        await kernel.register(TransferNode(), for: [.copy, .move])
    }

    func window() -> FileOpsCoordinator {
        let grid = PaneGridController(initialDirectory: root)
        // 不载入用户布局、偏好或目录监听。窗口不显示，不触发系统菜单。
        grid.view = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        let window = NSWindow(contentViewController: grid)
        window.isReleasedWhenClosed = false
        windows.append(window)
        let ops = FileOpsCoordinator(kernel: kernel, grid: grid, pasteboard: NSPasteboard(name: board.name))
        grid.coordinator = ops
        return ops
    }

    func close() {
        FileClipboard.shared(for: board).writeText("")
        windows.forEach { $0.close() }
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: root)
    }

    func labels(in view: NSView?) -> [String] {
        guard let view, !view.isHidden else { return [] }
        if let label = view as? NSTextField { return [label.stringValue] }
        return view.subviews.flatMap { labels(in: $0) }
    }

    func toasts(in host: FileOpsCoordinator) -> [String] {
        labels(in: host.grid?.viewIfLoaded)
    }

    func terminal(after previous: UUID? = nil) async throws -> OperationProjection {
        for await p in await kernel.projections() where p.id != previous && p.state.isTerminal {
            // 终态与窗口获取回执之间仍有一次 actor 切换。
            while FileClipboard.shared(for: board).isPastingCut { try await Task.sleep(for: .milliseconds(5)) }
            return p
        }
        throw CancellationError()
    }
}

private struct ClipboardConflict: ConflictArbiter {
    var decision: ConflictDecision?
    var duringConflict: @MainActor @Sendable () -> Void = {}

    func arbitrate(operation id: UUID, conflicts: [FileConflict]) async -> [URL: ConflictDecision]? {
        await duringConflict()
        guard let decision else { return nil }
        return Dictionary(uniqueKeysWithValues: conflicts.map { ($0.source, decision) })
    }
}

/// 用夹具目录填充真实表格，避免加载用户的列表设置和目录监听。
@MainActor
private final class ClipboardReveal: NSObject, FileRevealTarget, NSTableViewDataSource {
    private let directory: URL
    private let table = NSTableView()
    private var rows: [URL] = []
    var selection: [URL] { table.selectedRowIndexes.map { rows[$0] } }

    init(directory: URL) {
        self.directory = directory
        super.init()
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.dataSource = self
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func prepareReveal(_ url: URL, rename: Bool, focus: Bool) {
        #expect(!rename && focus)
        do {
            rows = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            table.reloadData()
            let index = try #require(rows.firstIndex { $0.standardizedFileURL == url.standardizedFileURL })
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } catch { Issue.record(error) }
    }
    func takePendingReveal() -> (url: URL, rename: Bool)? { nil }
}

/// 给真传输注入确定的取消位置，避免在复制过程中靠计时抢跑。
private struct CancelAfterFirstItem: OperationNode {
    var omitReceipt = false

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        let first = OperationSpec(kind: spec.kind, sources: Array(spec.sources.prefix(1)),
                                  destination: spec.destination, validateSource: spec.validateSource)
        let result = try await TransferNode().execute(first, context: context)
        if omitReceipt { throw CancellationError() }
        return OperationReceipt(id: result.id, filesDone: result.filesDone, bytesDone: result.bytesDone,
                                duration: result.duration, createdURLs: result.createdURLs,
                                transferredItems: result.transferredItems, wasCancelled: true)
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct FileClipboardTests {
    @Test(arguments: [false, true])
    func failedPasteOnlyShowsProgress(hasReceipt: Bool) async throws {
        struct Denied: OperationNode {
            func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        let f = try await ClipboardFixture()
        let first = f.window(), second = f.window()
        var shows = 0
        let progress = ProgressWindowController { _ in shows += 1 }
        defer { progress.window?.close(); f.close() }
        progress.start(kernel: f.kernel)
        if hasReceipt {
            // 部分落盘后仍按实际回执注册撤销。强制移动也不能再叠加一条失败吐司。
            first.cut([f.source, f.root.appendingPathComponent("missing.txt")])
            second.movePaste(into: f.target)
        } else {
            await f.kernel.register(Denied(), for: [.move])
            first.cut([f.source])
            second.paste(into: f.target)
        }
        let p = try await f.terminal()
        guard case let .failed(message, _) = p.state else { Issue.record("expected failure"); return }
        let deadline = ContinuousClock.now + .seconds(5)
        while shows == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let text = f.labels(in: progress.window?.contentView).joined(separator: "\n")
        #expect(shows == 1 && text.contains(message))
        #expect(text.contains(ProgressText.get("recover.transfer")))
        #expect(f.toasts(in: second).isEmpty)
        #expect(!first.isCut(f.source) && !second.isCut(f.source))
        #expect(second.undoManager.canUndo == hasReceipt)
        let receipt = await f.kernel.receipt(p.id)
        if hasReceipt {
            let result = try #require(receipt)
            #expect(result.transferredItems.map(\.source) == [f.source])
            #expect(text.contains(ProgressText.counts(result)) && text.contains("missing.txt"))
            #expect(try Data(contentsOf: f.result) == f.payload)
        } else {
            #expect(receipt == nil)
            #expect(try Data(contentsOf: f.source) == f.payload)
            first.paste(into: f.target)
            #expect(try await f.terminal(after: p.id).kind == .copy)
            #expect(try Data(contentsOf: f.source) == f.payload)
            #expect(try Data(contentsOf: f.result) == f.payload)
        }
    }

    @Test(arguments: [false, true])
    func cancellationDoesNotAuthorizeSameNameReplacement(duringConflict: Bool) async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window(), second = f.window()
        let other = Data("replacement".utf8)
        try Data("existing".utf8).write(to: f.result)
        await f.kernel.setArbiter(ClipboardConflict {
            if duringConflict {
                do { try other.write(to: f.source, options: .atomic) }
                catch { Issue.record(error) }
            }
        })
        first.cut([f.source])
        second.paste(into: f.target)
        let p = try await f.terminal()
        #expect(p.state == .cancelled)
        #expect(f.toasts(in: second) == [L10n.t("progress.cancelled")])
        #expect(first.isCut(f.source) == !duringConflict)
        if !duringConflict { try other.write(to: f.source, options: .atomic) }
        #expect(!first.isCut(f.source) && !second.isCut(f.source))
        try FileManager.default.removeItem(at: f.result)
        first.paste(into: f.target)
        let retry = try await f.terminal(after: p.id)
        #expect(try Data(contentsOf: f.source) == other)
        #expect(!first.undoManager.canUndo)
        if duringConflict {
            #expect(retry.kind == .copy)
            #expect(try Data(contentsOf: f.result) == other)
        } else {
            guard case .failed = retry.state else { Issue.record("expected stale source rejection"); return }
            #expect(!FileManager.default.fileExists(atPath: f.result.path))
        }
    }

    @Test func sameURLCopyInOtherWindowWins() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window(), second = f.window()
        first.cut([f.source])
        let change = f.board.changeCount
        #expect(first.isCut(f.source))
        #expect(second.isCut(f.source))
        second.copy([f.source])
        #expect(f.board.changeCount != change)
        #expect(!first.isCut(f.source))
        #expect(!second.isCut(f.source))
        first.paste(into: f.target)
        let p = try await f.terminal()
        #expect(p.kind == .copy)
        #expect(p.state == .completed)
        #expect(try Data(contentsOf: f.source) == f.payload)
        #expect(try Data(contentsOf: f.result) == f.payload)
    }

    @Test(arguments: [false, true])
    func cancelledConflictRetainsCutForRetry(delayed: Bool) async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window()
        let list = ClipboardReveal(directory: f.target)
        let existing = Data("old".utf8)
        try existing.write(to: f.result)
        await f.kernel.setArbiter(ClipboardConflict())
        first.cut([f.source])
        let change = f.board.changeCount
        first.paste(into: f.target, revealIn: list)
        let p = try await f.terminal()
        #expect(p.kind == .move)
        #expect(p.state == .cancelled)
        #expect(list.selection.isEmpty)
        #expect(f.toasts(in: first) == [L10n.t("progress.cancelled")])
        #expect(try Data(contentsOf: f.source) == f.payload)
        #expect(try Data(contentsOf: f.result) == existing)
        #expect(f.board.changeCount == change)
        #expect(first.isCut(f.source))
        #expect(!first.undoManager.canUndo)
        if delayed {
            let deadline = ContinuousClock.now + .seconds(5)
            while !f.toasts(in: first).isEmpty && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(f.toasts(in: first).isEmpty)
        }
        await f.kernel.setArbiter(ClipboardConflict(decision: .keepBoth))
        first.paste(into: f.target, revealIn: list)
        let retry = try await f.terminal(after: p.id)
        #expect(retry.kind == .move)
        #expect(retry.state == .completed)
        let landed = f.target.appendingPathComponent("a 2.txt")
        #expect(!FileManager.default.fileExists(atPath: f.source.path))
        #expect(try Data(contentsOf: f.result) == existing)
        #expect(try Data(contentsOf: landed) == f.payload)
        #expect(list.selection.map(\.standardizedFileURL) == [landed.standardizedFileURL])
        #expect(first.undoManager.canUndo)
        #expect(!first.isCut(f.source))
        #expect(f.toasts(in: first).isEmpty)
        try await Task.sleep(for: .milliseconds(520))
        #expect(f.toasts(in: first).isEmpty)
    }

    @Test func retryAndOldTimerPreserveUnrelatedMessages() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window(), second = f.window()
        try Data("old".utf8).write(to: f.result)
        await f.kernel.setArbiter(ClipboardConflict())
        first.cut([f.source])
        first.paste(into: f.target)
        let p = try await f.terminal()
        try #require(p.state == .cancelled)
        let cancelled = L10n.t("progress.cancelled")
        try #require(f.toasts(in: first) == [cancelled])
        try await Task.sleep(for: .milliseconds(1100))
        Toast.show(cancelled, in: second.grid?.viewIfLoaded?.window)
        #expect(f.toasts(in: first) == [cancelled])
        Toast.show("other error", in: first.grid?.viewIfLoaded?.window)
        await f.kernel.setArbiter(ClipboardConflict(decision: .keepBoth))
        first.paste(into: f.target)
        #expect(try await f.terminal(after: p.id).state == .completed)
        // 旧提示的 2 秒计时和 0.3 秒动画均已到期，新提示仍在自身显示期。
        try await Task.sleep(for: .milliseconds(1400))
        #expect(f.toasts(in: first) == ["other error"])
        #expect(f.toasts(in: second) == [cancelled])
        let pill = try #require(first.grid?.viewIfLoaded?.subviews.first { $0 is NSVisualEffectView })
        #expect(pill.alphaValue > 0.9)
    }

    @Test func cutMovesOnceAcrossWindows() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window()
        first.cut([f.source])
        let second = f.window()
        #expect(second.isCut(f.source))
        second.paste(into: f.target)
        #expect(FileClipboard.shared(for: f.board).isPastingCut)
        #expect(FileClipboard.shared(for: f.board).readFiles() == nil)
        first.paste(into: f.target)
        let p = try await f.terminal()
        #expect(p.kind == .move)
        #expect(p.state == .completed)
        #expect(!FileManager.default.fileExists(atPath: f.source.path))
        #expect(try Data(contentsOf: f.result) == f.payload)
        #expect(!first.isCut(f.source) && !second.isCut(f.source))
        #expect(!first.undoManager.canUndo)
        #expect(second.undoManager.canUndo)
        #expect(f.toasts(in: second).isEmpty)
    }

    @Test func externalWriteAndTextCommandsInvalidateOnlyTheirBoard() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window(), second = f.window()
        let other = NSPasteboard(name: .init("nspace.uitest.unrelated.\(UUID())"))
        defer { other.releaseGlobally() }
        first.cut([f.source])
        second.copyPaths([f.source], to: other)
        #expect(first.isCut(f.source))
        second.copyNames([f.source])
        #expect(f.board.string(forType: .string) == "a.txt")
        #expect(!first.isCut(f.source))
        first.cut([f.source])
        second.copyPaths([f.source])
        #expect(f.board.string(forType: .string) == f.source.path)
        #expect(!first.isCut(f.source))
        first.cut([f.source])
        // 模拟剪贴板历史工具读取并重放私有类型。
        let ownerType = NSPasteboard.PasteboardType("com.nspace.clipboard-owner")
        let marker = try #require(f.board.data(forType: ownerType))
        f.board.clearContents()
        try #require(f.board.writeObjects([f.source as NSURL]))
        try #require(f.board.setData(marker, forType: ownerType))
        #expect(!first.isCut(f.source) && !second.isCut(f.source))
        first.paste(into: f.target)
        #expect(try await f.terminal().kind == .copy)
        #expect(try Data(contentsOf: f.source) == f.payload)
        #expect(try Data(contentsOf: f.result) == f.payload)
    }

    @Test func externalWriteReleasesCutWithoutAnotherPaste() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window()
        first.cut([f.source])
        let clipboard = FileClipboard.shared(for: f.board)
        clipboard.beginMove()
        try #require(clipboard.isPastingCut)
        f.board.clearContents()
        try #require(f.board.setString("other", forType: .string))
        // isPastingCut 只读内存。不能靠下一次 isCut / 粘贴读板来触发清理。
        let deadline = ContinuousClock.now + .seconds(3)
        while clipboard.isPastingCut && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!clipboard.isPastingCut)
        #expect(!first.isCut(f.source))
    }

    @Test func cancelledConflictDoesNotReinstateCutAfterCopy() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window(), second = f.window()
        try Data("old".utf8).write(to: f.result)
        first.cut([f.source])
        await f.kernel.setArbiter(ClipboardConflict { second.copy([f.source]) })
        first.paste(into: f.target)
        let p = try await f.terminal()
        #expect(p.state == .cancelled)
        #expect(!first.isCut(f.source))
        try FileManager.default.removeItem(at: f.result)
        first.paste(into: f.target)
        #expect(try await f.terminal(after: p.id).kind == .copy)
        #expect(try Data(contentsOf: f.source) == f.payload)
        #expect(try Data(contentsOf: f.result) == f.payload)
    }

    @Test func lateMoveHereSuccessCannotConsumeNewCut() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window(), second = f.window()
        let next = f.root.appendingPathComponent("next.txt")
        try f.payload.write(to: next)
        try Data("old".utf8).write(to: f.result)
        first.cut([f.source])
        await f.kernel.setArbiter(ClipboardConflict(decision: .keepBoth) { second.cut([next]) })
        second.movePaste(into: f.target)
        let p = try await f.terminal()
        #expect(p.state == .completed)
        while !second.undoManager.canUndo { try await Task.sleep(for: .milliseconds(5)) }
        #expect(f.toasts(in: second) == [L10n.f("toast.movedN", 1)])
        #expect(try Data(contentsOf: f.target.appendingPathComponent("a 2.txt")) == f.payload)
        #expect(!first.isCut(f.source))
        #expect(first.isCut(next) && second.isCut(next))
        first.paste(into: f.target)
        #expect(try await f.terminal(after: p.id).kind == .move)
        #expect(!FileManager.default.fileExists(atPath: next.path))
        #expect(!second.isCut(next))
    }

    @Test func partialMoveDoesNotReplayCompletedSource() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window(), second = f.window()
        let skipped = f.root.appendingPathComponent("skip.txt")
        try f.payload.write(to: skipped)
        try Data("old".utf8).write(to: f.target.appendingPathComponent("skip.txt"))
        await f.kernel.setArbiter(ClipboardConflict(decision: .skip))
        first.cut([f.source, skipped])
        second.paste(into: f.target)
        let p = try await f.terminal()
        let receipt = try #require(await f.kernel.receipt(p.id))
        #expect(receipt.transferredItems.map(\.source) == [f.source])
        #expect(receipt.skippedSources == [skipped])
        #expect(f.toasts(in: second) == [TransferFeedback(receipt: receipt, requested: 2).message(move: true)])
        #expect(!first.isCut(f.source) && !first.isCut(skipped))
        #expect(second.undoManager.canUndo)
        #expect(!FileManager.default.fileExists(atPath: f.source.path))
        #expect(try Data(contentsOf: f.result) == f.payload)
        // 同名新文件出现时再次粘贴也不得移动它。
        let replacement = Data("different".utf8)
        try replacement.write(to: f.source)
        let another = f.root.appendingPathComponent("another", isDirectory: true)
        try FileManager.default.createDirectory(at: another, withIntermediateDirectories: false)
        first.paste(into: another)
        #expect(try await f.terminal(after: p.id).kind == .copy)
        #expect(try Data(contentsOf: f.source) == replacement)
        #expect(try Data(contentsOf: skipped) == f.payload)
    }

    @Test func cancelledAfterEmptyDirectoryAlreadyLandedConsumesCut() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window(), second = f.window()
        let empty = f.root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        await f.kernel.register(CancelAfterFirstItem(), for: [.move])
        first.cut([empty, f.source])
        second.paste(into: f.target)
        let p = try await f.terminal()
        let receipt = try #require(await f.kernel.receipt(p.id))
        #expect(p.state == .cancelled && receipt.wasCancelled)
        #expect(receipt.filesDone == 0 && receipt.transferredItems.count == 1)
        #expect(f.toasts(in: second) == [TransferFeedback(receipt: receipt, requested: 2).message(move: true)])
        #expect(!FileManager.default.fileExists(atPath: empty.path))
        #expect(FileManager.default.fileExists(atPath: f.target.appendingPathComponent("empty").path))
        #expect(try Data(contentsOf: f.source) == f.payload)
        #expect(!first.isCut(empty) && !second.isCut(f.source))
        #expect(second.undoManager.canUndo)
    }

    @Test func missingReceiptWithOneMovedSourceDoesNotRearmBatch() async throws {
        let f = try await ClipboardFixture()
        defer { f.close() }
        let first = f.window()
        let other = f.root.appendingPathComponent("other.txt")
        try f.payload.write(to: other)
        await f.kernel.register(CancelAfterFirstItem(omitReceipt: true), for: [.move])
        first.cut([f.source, other])
        first.paste(into: f.target)
        let p = try await f.terminal()
        #expect(p.state == .cancelled)
        #expect(await f.kernel.receipt(p.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.source.path))
        #expect(try Data(contentsOf: f.result) == f.payload)
        #expect(try Data(contentsOf: other) == f.payload)
        #expect(!first.isCut(f.source) && !first.isCut(other))
    }
}
