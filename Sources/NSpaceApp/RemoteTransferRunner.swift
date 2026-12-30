import Foundation
import NSpaceKernel
import RemoteLocations
import Synchronization

/// An isolated kernel per operation preserves the app's normal .copy registration.
/// Wait for its terminal projection even if the window requests cancellation.
enum RemoteTransferRunner {
    enum Outcome {
        case downloaded
        case uploaded(RemoteDirectory?)
    }

    static func run(_ transfer: RemoteTransferNode.Transfer, in session: RemoteSession) async throws -> Outcome {
        try await runWithPath(transfer, in: session).outcome
    }

    /// The confirmed path survives cancellation or failure of the subsequent refresh.
    static func runWithPath(_ transfer: RemoteTransferNode.Transfer, in session: RemoteSession,
                            using kernel: OperationKernel = OperationKernel(maxRetainedTerminalRuns: 1))
        async throws -> (outcome: Outcome, uploadedPath: RemotePath?) {
        let uploaded = Mutex<RemotePath?>(nil)
        let id = try await submit(transfer, in: session, using: kernel) { path in
            uploaded.withLock { $0 = path }
        }
        try await waitForCompletion(id, in: kernel)
        guard case .upload = transfer else { return (.downloaded, nil) }
        guard let actual = uploaded.withLock({ $0 }) else { throw RemoteError.outcomeUnknown }
        // Once the kernel confirms a commit, a failed refresh must never offer to upload again.
        return (.uploaded(try? await session.navigate(to: actual.parent)), actual)
    }

    static func submit(_ transfer: RemoteTransferNode.Transfer, in session: RemoteSession,
                       using kernel: OperationKernel,
                       onUpload: (@Sendable (RemotePath) -> Void)? = nil) async throws -> UUID {
        var node = RemoteTransferNode(session: session, transfer: transfer) { [weak kernel] id, bytes in
            guard let kernel else { return }
            await waitForTotals(id, bytes: bytes, in: kernel)
        }
        node.onUpload = onUpload
        await kernel.register(node, for: [.copy])
        try Task.checkCancellation()
        return await kernel.submit(node.spec)
    }

    // Reports are asynchronous and terminal runs ignore late events. Bound the
    // acknowledgement wait without cancelling the transfer or losing its receipt.
    static func waitForTotals(_ id: UUID, bytes: Int64, in kernel: OperationKernel,
                              timeout: Duration = .seconds(1)) async {
        let observation = Task {
            for await p in await kernel.projections() where p.id == id {
                if p.state.isTerminal || (p.filesTotal == 1 && p.bytesTotal == bytes) { return }
            }
        }
        let deadline = Task {
            try await Task.sleep(for: timeout)
            observation.cancel()
        }
        defer { deadline.cancel() }
        await observation.value
    }

    private static func waitForCompletion(_ id: UUID, in kernel: OperationKernel) async throws {
        let completion = Task {
            for await projection in await kernel.projections() where projection.id == id {
                switch projection.state {
                case .completed: return
                case .cancelled: throw CancellationError()
                case let .failed(code, _):
                    throw RemoteError.allCases.first { $0.localizedDescription == code } ?? .localIO
                default: continue
                }
            }
            throw RemoteError.invalidResponse
        }
        try await withTaskCancellationHandler {
            try await completion.value
        } onCancel: {
            Task { await kernel.cancel(id) }
        }
    }
}
