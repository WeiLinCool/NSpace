import Foundation
import NSpaceContracts
import NSpaceKernel
@testable import LocalOps
import Testing
@testable import NSpaceApp

/// 用阻塞节点固定队列间隙。替身只记录源内容，不调用系统解压或废纸篓。
private actor QueueProbe: OperationNode {
    let kernel: OperationKernel
    let blockCleanup: Bool
    let gate: AsyncStream<Void>
    private(set) var observations: [String] = []

    init(kernel: OperationKernel, blockCleanup: Bool, gate: AsyncStream<Void>) {
        self.kernel = kernel
        self.blockCleanup = blockCleanup
        self.gate = gate
    }

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        if spec.kind == .duplicate {
            for await _ in gate { break }
            return OperationReceipt(id: context.operationID, filesDone: 0, bytesDone: 0, duration: 0)
        }
        if spec.kind == .trash {
            return try LocalOpsNode().trashEntries(spec, context: context, started: Date()) { source in
                observations.append("trash " + (try String(contentsOf: source, encoding: .utf8)))
                return source.deletingLastPathComponent().appendingPathComponent("fake-trash")
            }
        }
        // 模拟节点在实际读取前调用共享的身份校验，替身不读取任何外部归档。
        try spec.validateSources()
        let source = try #require(spec.sources.first)
        let contents = try String(contentsOf: source, encoding: .utf8)
        observations.append("\(spec.kind.rawValue) \(contents)")
        let output = source.deletingLastPathComponent().appendingPathComponent("output")
        try Data(contents.utf8).write(to: output)
        if blockCleanup {
            // 解压成功回执尚未送回协调器时插入一个排在清理前的任务。
            await kernel.submit(.init(kind: .duplicate, sources: []))
        }
        return OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: 0,
                                duration: 0, createdURLs: [output])
    }
}

@MainActor @Suite(.serialized)
struct ArchiveQueueIdentityTests {
    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func recheckAfterQueueWait(cleanup: Bool, replace: Bool) async throws {
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-queue-\(UUID())", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("same.zip")
        try Data("old".utf8).write(to: source)
        let expected = try #require(ArchiveSource(source))
        let kernel = OperationKernel()
        let (gate, unblock) = AsyncStream<Void>.makeStream()
        defer { unblock.finish() }
        let probe = QueueProbe(kernel: kernel, blockCleanup: cleanup, gate: gate)
        await kernel.register(probe, for: [.duplicate, .extract, .trash])
        let grid = PaneGridController(initialDirectory: root)
        let coordinator = FileOpsCoordinator(kernel: kernel, grid: grid)
        let changes = await kernel.projections()
        if !cleanup { await kernel.submit(.init(kind: .duplicate, sources: [])) }
        let task = coordinator.startExtraction([expected], options: .init(), keepArchive: !cleanup)
        let target: OperationSpec.Kind = cleanup ? .trash : .extract
        var queued: UUID?
        var terminal: RunState?
        for await update in changes where update.kind == target {
            if update.state == .pending {
                queued = update.id
                if replace { try Data("new".utf8).write(to: source, options: .atomic) }
                #expect(expected.isCurrent == !replace)
                unblock.finish()
            }
            if update.state.isTerminal, update.id == queued {
                terminal = update.state
                break
            }
        }
        _ = await task.value
        let actual = await probe.observations
        let initial = cleanup ? ["extract old"] : []
        #expect(actual == initial + (replace ? [] : ["\(target.rawValue) old"]))
        if replace {
            guard case .failed = terminal else { Issue.record("替换后必须失败"); return }
        } else {
            #expect(terminal == .completed)
        }
        #expect(fm.fileExists(atPath: root.appendingPathComponent("output").path) == (cleanup || !replace))
        #expect(try String(contentsOf: source, encoding: .utf8) == (replace ? "new" : "old"))
    }
}
