import Foundation
import NSpaceContracts
import NSpaceKernel
import Testing

/// 模拟不能被 Task.cancel() 中断的外部回调，让测试决定它何时返回。
private actor ConflictGate {
    private let (arrivals, arrived) = AsyncStream<Void>.makeStream()
    private var pending: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            pending = continuation
            arrived.yield()
        }
    }

    func waitForArrival() async {
        for await _ in arrivals { return }
    }

    func release() {
        pending?.resume()
        pending = nil
    }
}

private struct ConflictNode: OperationNode {
    let executeBody: @Sendable (NodeContext) async throws -> OperationReceipt

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        try await executeBody(context)
    }
}

private struct ConflictReply: ConflictArbiter {
    let reply: @Sendable () async -> Void

    func arbitrate(operation id: UUID, conflicts: [FileConflict]) async -> [URL: ConflictDecision]? {
        await reply()
        return [conflicts[0].source: .replace]
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ConflictCancellationTests {
    // 只有模拟节点使用 URL，不读写文件。
    private let root = URL.temporaryDirectory.appending(path: "nspace-uitest-r04-kernel-\(UUID())")
    private var conflict: FileConflict {
        FileConflict(source: root.appending(path: "a"), existing: root.appending(path: "b"),
                     bothDirectories: false)
    }

    @Test func cancellationBeforeArbitrationAndWhileQueued() async {
        let kernel = OperationKernel()
        let scan = ConflictGate()
        await kernel.setArbiter(ConflictReply { Issue.record("已取消的任务不应请求裁决") })
        await kernel.register(ConflictNode { context in
            await scan.pause()
            let decisions = await context.resolveConflicts([conflict])
            #expect(decisions == nil)
            throw CancellationError()
        }, for: [.copy])
        let changes = await kernel.projections()
        let first = await kernel.submit(.init(kind: .copy, sources: []))
        await scan.waitForArrival()
        let queued = await kernel.submit(.init(kind: .copy, sources: []))
        await kernel.cancel(queued)
        await kernel.cancel(queued)
        #expect(await kernel.projection(queued)?.state == .cancelled)
        #expect(await kernel.projection(first)?.state == .scanning)
        await kernel.cancel(first)
        await scan.release()
        let terminal = await changes.first { $0.id == first && $0.state.isTerminal }
        #expect(terminal?.state == .cancelled)
    }

    @Test func lateDecisionCannotBlockNextRunOrRestartCancelledRun() async {
        let kernel = OperationKernel()
        let arbiter = ConflictGate()
        let (returned, didReturn) = AsyncStream<Bool>.makeStream()
        await kernel.setArbiter(ConflictReply {
            await arbiter.pause()
            didReturn.yield(Task.isCancelled)
        })
        await kernel.register(ConflictNode { context in
            guard await context.resolveConflicts([conflict]) != nil else { throw CancellationError() }
            Issue.record("迟到的替换决定不应交给已取消的节点")
            return OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: 1, duration: 0)
        }, for: [.copy])
        await kernel.register(ConflictNode { context in
            OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: 5, duration: 0)
        }, for: [.move])

        let changes = await kernel.projections()
        let first = await kernel.submit(.init(kind: .copy, sources: []))
        await arbiter.waitForArrival()
        #expect(await kernel.projection(first)?.state == .awaitingConflict)
        let next = await kernel.submit(.init(kind: .move, sources: []))
        #expect(await kernel.projection(next)?.state == .pending)
        await kernel.cancel(first)
        await kernel.cancel(first)

        var states: [RunState] = []
        for await update in changes {
            if update.id == first { states.append(update.state) }
            if update.id == next && update.state.isTerminal { break }
        }
        #expect(states == [.pending, .scanning, .awaitingConflict, .cancelled])
        #expect(await kernel.projection(next)?.state == .completed)
        // 必须在后续任务完成以后才给出旧答复。
        await arbiter.release()
        #expect(await returned.first(where: { _ in true }) == true)
        #expect(await kernel.projection(first)?.state == .cancelled)
        #expect(await kernel.receipt(first) == nil)
        #expect(await kernel.receipt(next)?.bytesDone == 5)
    }

    @Test(arguments: [false, true])
    func cancellationAfterCommitKeepsReceiptAndWaitsForNode(partial: Bool) async {
        let kernel = OperationKernel()
        let committed = ConflictGate()
        await kernel.setArbiter(ConflictReply {})
        await kernel.register(ConflictNode { context in
            let decisions = await context.resolveConflicts([conflict])
            #expect(decisions != nil)
            let receipt = OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: 7, duration: 0,
                createdURLs: [conflict.existing], failures: partial
                    ? [.init(url: conflict.source, errorClass: .external, message: "partial")] : [])
            await committed.pause()
            return receipt
        }, for: [.copy])
        let changes = await kernel.projections()
        let id = await kernel.submit(.init(kind: .copy, sources: []))
        await committed.waitForArrival()
        let next = await kernel.submit(.init(kind: .move, sources: []))
        await kernel.cancel(id)
        #expect(await kernel.projection(id)?.state == .running)
        #expect(await kernel.projection(next)?.state == .pending)
        await kernel.cancel(next)
        await committed.release()
        let final = await changes.first { $0.id == id && $0.state.isTerminal }
        let expected: RunState = partial ? .failed(message: "partial", errorClass: .external) : .completed
        #expect(final?.state == expected)
        #expect(final?.filesDone == 1)
        await kernel.cancel(id)
        #expect(await kernel.receipt(id)?.createdURLs == [conflict.existing])
        #expect(await kernel.receipt(id)?.failures.count == (partial ? 1 : 0))
    }
}
