import Foundation
import NSpaceContracts
import NSpaceKernel
import Testing
@testable import NSpaceApp
@testable import RemoteLocations

private actor TransferFixture: RemoteProvider {
    enum Mode { case download, cancelAfterCommit, cancelDuringWrite, upload, uncertain, refreshFailure }
    let mode: Mode
    let source: URL
    let size: Int64?
    let started = AsyncStream<Void>.makeStream()
    private(set) var uploaded: Data?
    private(set) var snapshot: URL?

    init(_ mode: Mode, original: URL, size: Int64? = nil) {
        self.mode = mode
        source = original
        self.size = size
    }

    func connect(_ settings: RemoteSettings) {}
    func disconnect() {}

    func list(_ directory: RemotePath) throws -> [RemoteEntry] {
        if mode == .refreshFailure && uploaded != nil { throw RemoteError.timeout }
        switch mode {
        case .download, .cancelAfterCommit, .cancelDuringWrite:
            return [RemoteEntry(path: try directory.appending("item"), isDirectory: false, size: size)]
        default: return []
        }
    }

    func download(_ path: RemotePath, to directory: URL) async throws -> URL {
        let url = try await RemoteLocalFiles.download(path, to: directory) { [started, mode] temporary in
            try Data("abc".utf8).write(to: temporary, options: .withoutOverwriting)
            if mode == .cancelDuringWrite {
                started.continuation.yield()
                try await Task.sleep(for: .seconds(10))
            }
        }
        if mode == .cancelAfterCommit {
            started.continuation.yield()
            try await Task.sleep(for: .seconds(10))
        }
        return url
    }

    func upload(_ file: URL, to destination: RemotePath) async throws {
        snapshot = file
        // Equivalent to a delayed protocol preflight. The caller changes the
        // source before the provider even opens the bytes it will send.
        try Data("changed!".utf8).write(to: source, options: .atomic)
        uploaded = try Data(contentsOf: file)
        if mode == .uncertain {
            started.continuation.yield()
            do { try await Task.sleep(for: .seconds(10)) }
            catch { throw RemoteError.outcomeUnknown }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct RemoteTransferRunnerTests {
    private func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-remote-run-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func run(_ transfer: RemoteTransferNode.Transfer, session: RemoteSession,
                     cancelAfter signal: AsyncStream<Void>? = nil) async throws -> (OperationProjection, OperationReceipt?) {
        let kernel = OperationKernel()
        let stream = await kernel.projections()
        let id = try await RemoteTransferRunner.submit(transfer, in: session, using: kernel)
        if let signal {
            for await _ in signal { break }
            await kernel.cancel(id)
        }
        for await event in stream where event.id == id && event.state.isTerminal {
            return (event, await kernel.receipt(id))
        }
        throw RemoteError.invalidResponse
    }

    @Test(arguments: [nil, 1, 9] as [Int64?])
    func finalTotalsUsePublishedBytes(size: Int64?) async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = TransferFixture(.download, original: dir, size: size)
        let session = RemoteSession(provider: provider)
        let listing = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: dir))
        let entry = try #require(listing.entries.first)
        let (final, receipt) = try await run(.download(entry, to: dir), session: session)
        #expect(final.state == .completed && final.filesDone == 1 && final.filesTotal == 1)
        #expect(final.bytesDone == 3 && final.bytesTotal == 3 && receipt?.bytesDone == 3)
        let url = try #require(receipt?.createdURLs.first)
        #expect(try Data(contentsOf: url) == Data("abc".utf8))
        await session.disconnect()
    }

    @Test(arguments: [false, true])
    func cancellationRespectsPublication(committed: Bool) async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = TransferFixture(committed ? .cancelAfterCommit : .cancelDuringWrite, original: dir)
        let session = RemoteSession(provider: provider)
        let listing = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: dir))
        let entry = try #require(listing.entries.first)
        let (final, receipt) = try await run(.download(entry, to: dir), session: session,
                                             cancelAfter: provider.started.stream)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        if committed {
            #expect(final.state == .completed && receipt?.bytesDone == 3)
            #expect(names == ["item"])
        } else {
            #expect(final.state == .cancelled && receipt == nil)
            #expect(names.isEmpty)
        }
        await session.disconnect()
    }

    @Test func uploadUsesOriginalBytesAndRemovesSnapshot() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("item")
        try Data("abc".utf8).write(to: file)
        let provider = TransferFixture(.upload, original: file)
        let session = RemoteSession(provider: provider)
        _ = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: dir))
        let (final, receipt) = try await run(.upload(file, to: .root), session: session)
        #expect(final.state == .completed && final.bytesTotal == 3 && final.bytesDone == 3)
        #expect(receipt?.bytesDone == 3)
        #expect(await provider.uploaded == Data("abc".utf8))
        #expect(try Data(contentsOf: file) == Data("changed!".utf8))
        let snapshot = try #require(await provider.snapshot)
        #expect(!FileManager.default.fileExists(atPath: snapshot.deletingLastPathComponent().path))
        await session.disconnect()
    }

    @Test func cancelledCallerStillSeesUncertainOutcome() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("item")
        try Data([1]).write(to: file)
        let provider = TransferFixture(.uncertain, original: file)
        let session = RemoteSession(provider: provider)
        _ = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: dir))
        let work = Task { try await RemoteTransferRunner.run(.upload(file, to: .root), in: session) }
        for await _ in provider.started.stream { break }
        work.cancel()
        await #expect(throws: RemoteError.outcomeUnknown) { try await work.value }
        let snapshot = try #require(await provider.snapshot)
        #expect(!FileManager.default.fileExists(atPath: snapshot.deletingLastPathComponent().path))
        await session.disconnect()
    }

    @Test func refreshFailureDoesNotTurnUploadIntoFailure() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("item")
        try Data([1]).write(to: file)
        let provider = TransferFixture(.refreshFailure, original: file)
        let session = RemoteSession(provider: provider)
        _ = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: dir))
        let result = try await RemoteTransferRunner.run(.upload(file, to: .root), in: session)
        guard case .uploaded(nil) = result else { Issue.record("expected refresh-only failure"); return }
        #expect(await provider.uploaded == Data([1]))
        await session.disconnect()
    }
}
