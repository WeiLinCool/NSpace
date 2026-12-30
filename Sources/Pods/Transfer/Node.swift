import Foundation
import NSpaceContracts

/// 传输节点（copy / move / duplicate）。构造零参注入（Axiom 2：无全局可变状态）。
public struct TransferNode: OperationNode {
    public init() {}

    public func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        let started = Date()
        var plan = TransferPlan(mode: spec.kind == .move ? .move : .copy)
        var items: [TransferredItem] = []
        var done = ScanTotals()
        var wasCancelled = false
        do {
            try makePlan(spec, plan: &plan)
            context.report(.scanTotals(files: plan.totals.files, bytes: plan.totals.bytes))
            try await resolveConflicts(plan: &plan, context: context)

            let flag = CancelFlag()
            try await withTaskCancellationHandler {
                for entry in plan.entries {
                    try Task.checkCancellation()
                    // 暂存进度只在顶层项交付后计入凭证。
                    let progress = ProgressAggregator(completed: done, report: context.report)
                    do {
                        try await transferEntry(entry, mode: plan.mode, flag: flag, progress: progress,
                                                validateSource: spec.validateSource)
                        items.append(TransferredItem(source: entry.source, destination: entry.destination,
                                                     merged: entry.merge))
                        done = progress.snapshot()
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        plan.failures.append(transferFailure(error, source: entry.source))
                    }
                }
            } onCancel: {
                flag.set()
            }
        } catch is CancellationError {
            guard !items.isEmpty || !plan.failures.isEmpty else { throw CancellationError() }
            wasCancelled = true
        }
        return OperationReceipt(id: context.operationID, filesDone: done.files, bytesDone: done.bytes,
                                duration: Date().timeIntervalSince(started),
                                createdURLs: items.map(\.destination), failures: plan.failures,
                                transferredItems: items, skippedSources: plan.skippedSources,
                                wasCancelled: wasCancelled)
    }
}
