import AppKit
import NSpaceContracts
import NSpaceKernel
import Testing
import Transfer
@testable import NSpaceApp

/// 截住 AppKit 挂载动作，实际面板、按钮和目标照常工作。endSheet 同步回调以覆盖重入。
@MainActor
private final class ConflictHost: NSWindow {
    private(set) var panel: NSWindow?
    private(set) var endCount = 0
    private(set) var completion: ((NSApplication.ModalResponse) -> Void)?
    private let (opened, open) = AsyncStream<Void>.makeStream()
    private let (closed, closeEvent) = AsyncStream<Void>.makeStream()

    override func beginSheet(_ sheetWindow: NSWindow,
                             completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        #expect(panel == nil)
        panel = sheetWindow
        sheetWindow.isReleasedWhenClosed = false
        completion = handler
        open.yield()
    }

    override func endSheet(_ sheetWindow: NSWindow) {
        #expect(sheetWindow === panel)
        endCount += 1
        panel = nil
        completion?(.cancel)
        closeEvent.yield()
    }

    func waitForPanel() async throws -> NSWindow {
        var events = opened.makeAsyncIterator()
        _ = await events.next()
        let sheet = try #require(panel)
        #expect(!sheet.isVisible && !isVisible)
        return sheet
    }

    func waitForEnd() async {
        var events = closed.makeAsyncIterator()
        _ = await events.next()
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct ConflictSheetCancellationTests {
    private let root = URL.temporaryDirectory.appending(path: "nspace-uitest-r04-sheet-\(UUID())",
                                                        directoryHint: .isDirectory)
    private var destination: URL { root.appending(path: "destination", directoryHint: .isDirectory) }
    private var conflict: FileConflict {
        FileConflict(source: root.appending(path: "same.txt"),
                     existing: destination.appending(path: "same.txt"), bothDirectories: false)
    }

    private func makeHost() -> ConflictHost {
        _ = NSApplication.shared
        let window = ConflictHost(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                                  styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func button(_ action: String, in window: NSWindow) throws -> NSButton {
        func find(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.action == NSSelectorFromString(action) { return button }
            for child in view.subviews { if let match = find(in: child) { return match } }
            return nil
        }
        let root = try #require(window.contentView)
        return try #require(find(in: root))
    }

    @Test func progressCancellationReleasesRealTransferBeforeAnyOldReply() async throws {
        let host = makeHost()
        defer { host.close() }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let nextSource = root.appending(path: "next.txt")
        try Data("new".utf8).write(to: conflict.source)
        try Data("old".utf8).write(to: conflict.existing)
        try Data("next".utf8).write(to: nextSource)

        let kernel = OperationKernel()
        await kernel.register(TransferNode(), for: [.copy])
        var prompted: [UUID] = []
        await kernel.setArbiter(ConflictSheet { id in prompted.append(id); return host })
        let (shown, signal) = AsyncStream<Void>.makeStream()
        let progress = ProgressWindowController(showPanel: { _ in signal.yield() })
        defer { progress.close() }
        progress.start(kernel: kernel)
        let changes = await kernel.projections()
        let first = await kernel.submit(.init(kind: .copy, sources: [conflict.source], destination: destination))
        let oldPanel = try await host.waitForPanel()
        let lateReplace = try button("onReplace", in: oldPanel)
        let oldTarget = try #require(lateReplace.target)
        // 等真正的进度窗展示请求，窗口始终不上屏。
        var presentations = shown.makeAsyncIterator()
        _ = await presentations.next()
        let window = try #require(progress.window)
        #expect(!window.isVisible)
        let waiting = await kernel.projection(first)
        #expect(waiting?.state == .awaitingConflict && waiting?.filesTotal == 1 && waiting?.filesDone == 0)
        let cancel = try button("cancelTapped", in: window)
        try #require(cancel.isEnabled && !cancel.isHidden)
        try #require(cancel.sendAction(cancel.action, to: cancel.target))
        let next = await kernel.submit(.init(kind: .copy, sources: [nextSource], destination: destination))

        var terminals: [UUID] = []
        for await update in changes where update.state.isTerminal {
            terminals.append(update.id)
            if update.id == next { break }
        }
        await host.waitForEnd()
        #expect(terminals == [first, next])
        #expect(await kernel.projection(first)?.state == .cancelled)
        #expect(await kernel.projection(next)?.state == .completed)
        #expect(await kernel.receipt(next)?.filesDone == 1)
        #expect(prompted == [first])
        #expect(host.panel == nil && host.endCount == 1)
        #expect(lateReplace.sendAction(lateReplace.action, to: oldTarget))
        host.completion?(.OK)
        #expect(host.endCount == 1)
        #expect(await kernel.receipt(first) == nil)
        #expect(try Data(contentsOf: conflict.existing) == Data("old".utf8))
        #expect(try Data(contentsOf: conflict.source) == Data("new".utf8))
        #expect(try Data(contentsOf: destination.appending(path: "next.txt")) == Data("next".utf8))
    }

    @Test func alreadyCancelledDoesNotPresent() async {
        let sheet = ConflictSheet { _ in Issue.record("不应尝试挂载已取消的面板"); return nil }
        let request = Task { await sheet.arbitrate(operation: UUID(), conflicts: [conflict]) }
        request.cancel() // 同一 MainActor，尚未把执行权交给请求。
        #expect(await request.value == nil)
    }

    @Test func cancellingOnePanelLeavesParallelDecisionAndLateCallbacksIsolated() async throws {
        let first = makeHost(), other = makeHost()
        defer { first.close(); other.close() }
        let id = UUID()
        let sheet = ConflictSheet { $0 == id ? first : other }
        let a = Task { await sheet.arbitrate(operation: id, conflicts: [conflict]) }
        let old = try await first.waitForPanel()
        let cancel = try button("onCancel", in: old)
        let target = try #require(cancel.target)
        let b = Task { await sheet.arbitrate(operation: UUID(), conflicts: [conflict]) }
        let live = try await other.waitForPanel()
        a.cancel()
        a.cancel()
        #expect(await a.value == nil)
        #expect(first.endCount == 1 && first.panel == nil)
        #expect(cancel.sendAction(cancel.action, to: target))
        first.completion?(.OK)
        #expect(first.endCount == 1 && other.endCount == 0 && other.panel === live)
        let replace = try button("onReplace", in: live)
        try #require(replace.sendAction(replace.action, to: replace.target))
        guard case .replace? = await b.value?[conflict.source] else {
            Issue.record("另一窗口应独立返回替换决定")
            return
        }
        #expect(other.endCount == 1)
    }

    enum Dismissal: CaseIterable { case host, panel, externalEnd, doubleClick, replyAfterCancel }

    @Test(arguments: Dismissal.allCases)
    func closeOrCancelFinishesOnce(_ dismissal: Dismissal) async throws {
        let host = makeHost()
        defer { if dismissal != .host { host.close() } }
        let sheet = ConflictSheet { _ in host }
        let request = Task { await sheet.arbitrate(operation: UUID(), conflicts: [conflict]) }
        let panel = try await host.waitForPanel()
        let cancel = try button("onCancel", in: panel)
        let target = try #require(cancel.target)
        switch dismissal {
        case .host: host.close()
        case .panel: panel.close()
        case .externalEnd: host.endSheet(panel)
        case .doubleClick:
            #expect(cancel.sendAction(cancel.action, to: target))
            #expect(cancel.sendAction(cancel.action, to: target))
        case .replyAfterCancel:
            // 取消已发出，MainActor 尚未执行 onCancel 的收尾，此时按钮回调先到。
            request.cancel()
            let replace = try button("onReplace", in: panel)
            #expect(replace.sendAction(replace.action, to: target))
        }
        #expect(await request.value == nil)
        host.completion?(.cancel)
        #expect(host.endCount == 1 && host.panel == nil)
    }
}
