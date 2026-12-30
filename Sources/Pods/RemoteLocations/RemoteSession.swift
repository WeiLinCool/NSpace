import Foundation
import NSpaceContracts

extension RemoteSession {
    /// Actors are reentrant across awaits. Reject overlapping commands and drain
    /// the one active job on disconnect, even if a provider ignores cancellation.
    private func run<Result: Sendable>(
        _ operation: @escaping @Sendable (any RemoteProvider) async throws -> Result
    ) async throws -> Result {
        guard !closed else { throw RemoteError.notConnected }
        guard active == nil else { throw RemoteError.busy }
        try Task.checkCancellation()
        let job = Task { [provider] in
            try Task.checkCancellation()
            return try await operation(provider)
        }
        active = { job.cancel(); _ = await job.result }
        defer { active = nil }
        do {
            return try await withTaskCancellationHandler {
                try await job.value
            } onCancel: { job.cancel() }
        } catch {
            // Suppress raw transport errors. A cancellation request by itself
            // cannot erase a provider's real failure or an uncertain commit.
            if error is CancellationError || error as? RemoteError == .cancelled {
                throw CancellationError()
            }
            if let safe = error as? RemoteError { throw safe }
            if let urlError = error as? URLError {
                switch urlError.code {
                case .cancelled: throw CancellationError()
                case .timedOut: throw RemoteError.timeout
                default: throw RemoteError.network
                }
            }
            throw RemoteError.localIO
        }
    }

    func read(_ path: RemotePath, connecting settings: RemoteSettings?) async throws -> RemoteDirectory {
        let previous = current
        let listing = try await run { provider in
            do {
                if let settings { try await provider.connect(settings) }
                try Task.checkCancellation()
                let snapshot: RemoteDirectory
                if let cloud = provider as? CloudDriveProvider {
                    snapshot = try await cloud.snapshot(path, from: previous)
                } else {
                    snapshot = RemoteDirectory(path: path, entries: try await provider.list(path))
                }
                try Task.checkCancellation()
                // An S3 object "a" and the prefix "a/" may coexist.
                var files = Set<RemotePath>()
                var folders = Set<RemotePath>()
                for entry in snapshot.entries {
                    try Task.checkCancellation()
                    let unique = entry.isDirectory ? folders.insert(entry.path).inserted : files.insert(entry.path).inserted
                    guard !entry.path.isRoot, entry.path.parent == path,
                          (entry.size ?? 0) >= 0, unique else {
                        throw RemoteError.invalidResponse
                    }
                }
                let sorted = snapshot.entries.sorted {
                    if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                try Task.checkCancellation()
                return RemoteDirectory(path: path, entries: sorted, omittedCount: snapshot.omittedCount,
                                       localID: snapshot.localID)
            } catch {
                if settings != nil { await provider.disconnect() }
                throw error
            }
        }
        guard !closed else { throw CancellationError() }
        try Task.checkCancellation()
        current = listing
        return listing
    }

    func perform(_ transfer: RemoteTransferNode.Transfer, context: NodeContext,
                 waitForTotals: (@Sendable (UUID, Int64) async -> Void)? = nil,
                 onUpload: (@Sendable (RemotePath) -> Void)? = nil) async throws -> OperationReceipt {
        guard let current else { throw RemoteError.notConnected }
        return try await run { provider in
            func reportTotals(_ count: Int64) async {
                context.report(.scanTotals(files: 1, bytes: count))
                await waitForTotals?(context.operationID, count)
            }

            let start = Date()
            let estimate: Int64?
            let bytes: Int64
            let created: [URL]
            switch transfer {
            case let .download(entry, directory):
                guard !entry.isDirectory, current.entries.contains(entry) else { throw RemoteError.invalidPath }
                estimate = entry.size
                let result = try await RemoteLocalFiles.receiving(entry.path, to: directory) {
                    await reportTotals(estimate ?? 0)
                    try Task.checkCancellation()
                    if let cloud = provider as? CloudDriveProvider {
                        return try await cloud.download(entry.path, to: directory, from: current)
                    }
                    return try await provider.download(entry.path, to: directory)
                }
                bytes = result.bytes
                created = [result.url]
            case let .upload(file, directory):
                guard directory == current.path else { throw RemoteError.invalidPath }
                let scoped = file.startAccessingSecurityScopedResource()
                defer { if scoped { file.stopAccessingSecurityScopedResource() } }
                let source = try RemoteLocalFiles.uploadInfo(file)
                let target = try directory.appending(file.lastPathComponent)
                // Fast visible conflict check. The provider must ALSO require exclusive creation.
                guard !current.entries.contains(where: { $0.path == target }) else { throw RemoteError.conflict }
                estimate = source.st_size
                await reportTotals(source.st_size)
                try Task.checkCancellation()
                var published = target
                if let cloud = provider as? CloudDriveProvider {
                    bytes = try await cloud.upload(file, to: target, from: current, expected: source)
                } else {
                    bytes = try await RemoteLocalFiles.uploadSnapshot(file, expected: source) { snapshot in
                        if let ftp = provider as? FTPProvider {
                            // STOU can choose a different basename after a concurrent creation.
                            let actual = try await ftp.uploadNamed(snapshot, to: target)
                            guard !actual.isRoot, actual.parent == directory else { throw RemoteError.outcomeUnknown }
                            published = actual
                        } else {
                            try await provider.upload(snapshot, to: target)
                        }
                    }
                }
                onUpload?(published)
                created = []
            }
            // The commit is authoritative. A late cancellation must not hide a completed transfer.
            if (estimate ?? 0) != bytes { await reportTotals(bytes) }
            context.report(.progress(filesDone: 1, bytesDone: bytes, currentPath: nil))
            return OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: bytes,
                                    duration: Date().timeIntervalSince(start), createdURLs: created)
        }
    }
}
