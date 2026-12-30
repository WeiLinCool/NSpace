import Foundation
import NSpaceContracts
import NSpaceKernel
import Testing
import Transfer

/// 在真实节点已交付所有项、内核尚未收到回执的间隙发取消。
private struct CancelAfterDelivery: OperationNode {
    let cancel: @Sendable (UUID) async -> Void

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        let receipt = try await TransferNode().execute(spec, context: context)
        await cancel(context.operationID)
        return receipt
    }
}

private struct TransferChoices: ConflictArbiter {
    func arbitrate(operation id: UUID, conflicts: [FileConflict]) async -> [URL: ConflictDecision]? {
        Dictionary(uniqueKeysWithValues: conflicts.map {
            ($0.source, $0.source.lastPathComponent == "skip" ? ConflictDecision.skip : .keepBoth)
        })
    }
}

@Suite(.timeLimit(.minutes(1)))
struct TransferCancellationTests {
    private let root = URL.temporaryDirectory.appending(path: "nspace-uitest-r04-transfer-\(UUID())",
                                                        directoryHint: .isDirectory)
    private var dst: URL { root.appending(path: "out", directoryHint: .isDirectory) }
    private let kernel = OperationKernel()

    private func prepare() throws {
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        for name in ["a", "b", "c", "skip"] {
            try Data(name.utf8).write(to: root.appending(path: name))
        }
    }

    private func run(_ spec: OperationSpec) async throws -> OperationProjection {
        let events = await kernel.projections()
        let id = await kernel.submit(spec)
        return try #require(await events.first { $0.id == id && $0.state.isTerminal })
    }

    @Test(arguments: [OperationSpec.Kind.move, .copy], [false, true])
    func cancelAfterFirstLanding(kind: OperationSpec.Kind, withFailure: Bool) async throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appending(path: "a"), b = root.appending(path: "b"), c = root.appending(path: "c")
        let skip = root.appending(path: "skip"), missing = root.appending(path: "missing")
        let landed = dst.appending(path: "a 2")
        for name in ["skip", "a"] { try Data("old".utf8).write(to: dst.appending(path: name)) }
        await kernel.register(TransferNode(), for: [.move, .copy])
        await kernel.setArbiter(TransferChoices())
        let sources = (withFailure ? [missing] : []) + [skip, a, b, c]
        let final = try await run(.init(kind: kind, sources: sources, destination: dst) { url in
            // 预扫时尚无 a 2。第二项执行前复检时首项已原子发布，此时才取消内核驱动的任务。
            if url == b, FileManager.default.fileExists(atPath: landed.path) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        })
        let receipt = try #require(await kernel.receipt(final.id))
        #expect(receipt.wasCancelled)
        if withFailure {
            guard case .failed(let message, _) = final.state else {
                Issue.record("真实失败必须优先于取消")
                return
            }
            #expect(message == receipt.failures.first?.message)
        } else {
            #expect(final.state == .cancelled)
        }
        #expect(receipt.failures.map(\.url) == (withFailure ? [missing] : []))
        #expect(receipt.skippedSources == [skip])
        #expect(receipt.transferredItems == [.init(source: a, destination: landed)])
        #expect(receipt.createdURLs == [landed])
        #expect(final.filesDone == 1 && final.bytesDone == 1)
        #expect(receipt.filesDone == 1 && receipt.bytesDone == 1)
        #expect(try Data(contentsOf: landed) == Data("a".utf8))
        #expect(try Data(contentsOf: dst.appending(path: "a")) == Data("old".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dst.path).sorted() == ["a", "a 2", "skip"])
        for url in [skip, b, c] { #expect(try Data(contentsOf: url) == Data(url.lastPathComponent.utf8)) }

        if kind == .move {
            // 仅用 R02 现有的成功项字段还原原名，绝不碰原来同名的目标。
            let item = try #require(receipt.transferredItems.first)
            let undo = try await run(.init(kind: .move, sources: [item.destination],
                destination: item.source.deletingLastPathComponent(), newName: item.source.lastPathComponent))
            #expect(undo.state == .completed)
            #expect(try Data(contentsOf: a) == Data("a".utf8))
            #expect(!FileManager.default.fileExists(atPath: landed.path))
            #expect(try Data(contentsOf: dst.appending(path: "a")) == Data("old".utf8))
        }
    }

    @Test(arguments: [false, true])
    func cancelAtEmptyDirectoryPublication(hasNext: Bool) async throws {
        // 同卷移动在 rename 成功后才发进度，此刻节点尚未追加 transferredItems。
        struct CancelAtPublication: OperationNode {
            func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
                let observed = NodeContext(operationID: context.operationID, report: { event in
                    context.report(event)
                    if case .progress(0, _, _) = event { withUnsafeCurrentTask { $0?.cancel() } }
                }, resolveConflicts: context.resolveConflicts)
                return try await TransferNode().execute(spec, context: observed)
            }
        }
        try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = root.appending(path: "empty", directoryHint: .isDirectory)
        let b = root.appending(path: "b")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        await kernel.register(CancelAtPublication(), for: [.move])
        let final = try await run(.init(kind: .move, sources: hasNext ? [empty, b] : [empty], destination: dst))
        let receipt = try #require(await kernel.receipt(final.id))
        #expect(final.state == (hasNext ? .cancelled : .completed))
        #expect(receipt.wasCancelled == hasNext)
        #expect(receipt.filesDone == 0 && receipt.bytesDone == 0)
        #expect(receipt.transferredItems.map(\.source) == [empty])
        #expect(receipt.failures.isEmpty && receipt.skippedSources.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dst.path) == ["empty"])
        #expect(!FileManager.default.fileExists(atPath: empty.path))
        #expect(try Data(contentsOf: b) == Data("b".utf8))
    }

    @Test(arguments: [false, true])
    func cancellationAfterNodeReturnsCannotRewriteOutcome(withFailure: Bool) async throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        await kernel.register(CancelAfterDelivery { [weak kernel] in await kernel?.cancel($0) }, for: [.move])
        let a = root.appending(path: "a"), b = root.appending(path: "b"), missing = root.appending(path: "missing")
        let final = try await run(.init(kind: .move, sources: withFailure ? [a, missing, b] : [a, b], destination: dst))
        let receipt = try #require(await kernel.receipt(final.id))
        #expect(!receipt.wasCancelled)
        #expect(receipt.transferredItems.map(\.source) == [a, b])
        #expect(receipt.failures.map(\.url) == (withFailure ? [missing] : []))
        #expect(final.filesDone == 2 && final.bytesDone == 2)
        if withFailure {
            guard case .failed = final.state else { Issue.record("真实部分失败被覆盖"); return }
        } else {
            #expect(final.state == .completed)
        }
        #expect(try Data(contentsOf: dst.appending(path: "a")) == Data("a".utf8))
        #expect(try Data(contentsOf: dst.appending(path: "b")) == Data("b".utf8))
    }

    @Test(arguments: [false, true])
    func cancellationDuringScanKeepsOnlyPriorFailures(withFailure: Bool) async throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        await kernel.register(TransferNode(), for: [.move])
        let a = root.appending(path: "a"), b = root.appending(path: "b"), missing = root.appending(path: "missing")
        let final = try await run(.init(kind: .move, sources: withFailure ? [missing, a, b] : [a, b],
                                        destination: dst) { url in
            if url == a { withUnsafeCurrentTask { $0?.cancel() } }
        })
        if withFailure {
            let receipt = try #require(await kernel.receipt(final.id))
            #expect(receipt.wasCancelled)
            #expect(receipt.transferredItems.isEmpty)
            #expect(receipt.failures.map(\.url) == [missing])
            guard case .failed = final.state else { Issue.record("预扫发现的失败不能被抹掉"); return }
        } else {
            #expect(final.state == .cancelled)
            #expect(await kernel.receipt(final.id) == nil)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dst.path).isEmpty)
        #expect(try Data(contentsOf: a) == Data("a".utf8))
        #expect(try Data(contentsOf: b) == Data("b".utf8))
    }
}
