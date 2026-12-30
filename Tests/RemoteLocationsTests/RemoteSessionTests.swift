import Foundation
import NSpaceContracts
import Testing
@testable import RemoteLocations

private actor ListingFixture: RemoteProvider {
    let started = AsyncStream<Void>.makeStream()
    private(set) var connected = false

    func connect(_ settings: RemoteSettings) { connected = true }
    func disconnect() { connected = false }

    func list(_ directory: RemotePath) async throws -> [RemoteEntry] {
        switch directory.name {
        case "unrelated":
            return [RemoteEntry(path: try RemotePath("wrong/child"), isDirectory: false)]
        case "duplicate":
            let file = RemoteEntry(path: try directory.appending("file"), isDirectory: false)
            return [file, file]
        case "negative":
            return [RemoteEntry(path: try directory.appending("file"), isDirectory: false, size: -1)]
        case "failure":
            throw URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "do-not-display"])
        case "wait":
            started.continuation.yield()
            try await Task.sleep(for: .seconds(8))
            return []
        default:
            return [
                RemoteEntry(path: try directory.appending("item10"), isDirectory: false),
                RemoteEntry(path: try directory.appending("item2"), isDirectory: false),
                RemoteEntry(path: try directory.appending("item2"), isDirectory: true)
            ]
        }
    }

    func download(_ path: RemotePath, to directory: URL) throws -> URL { throw RemoteError.unsupported }
    func upload(_ file: URL, to destination: RemotePath) throws { throw RemoteError.unsupported }
}

@Suite struct RemoteSessionTests {
    private func connect(_ session: RemoteSession) async throws -> RemoteDirectory {
        let url = try #require(URL(string: "https://fixture.invalid"))
        return try await session.connect(RemoteSettings(kind: .webDAV, endpoint: url))
    }

    @Test func publicationIsAtomicAndErrorsAreSanitized() async throws {
        let fixture = ListingFixture()
        let session = RemoteSession(provider: fixture)
        await #expect(throws: RemoteError.notConnected) { try await session.navigate(to: .root) }
        let root = try await connect(session)
        #expect(root.entries.map(\.name) == ["item2", "item2", "item10"])
        #expect(root.entries.first?.isDirectory == true)
        let nested = try await session.navigate(to: RemotePath("item2"))
        for name in ["unrelated", "duplicate", "negative"] {
            await #expect(throws: RemoteError.invalidResponse) {
                try await session.navigate(to: RemotePath(name))
            }
        }
        await #expect(throws: RemoteError.timeout) { try await session.navigate(to: RemotePath("failure")) }
        #expect(await session.current == nested)
        #expect(try await session.navigate(to: nested.path.parent) == root)
        await session.disconnect()
        #expect(await session.current == nil)
        #expect(await !fixture.connected)
        await #expect(throws: RemoteError.notConnected) { try await session.navigate(to: .root) }
    }

    @Test func busyAndCancellationPreserveTheLastDirectory() async throws {
        let fixture = ListingFixture()
        let session = RemoteSession(provider: fixture)
        let root = try await connect(session)
        var signals = fixture.started.stream.makeAsyncIterator()
        let first = Task { try await session.navigate(to: RemotePath("wait")) }
        _ = await signals.next()
        await #expect(throws: RemoteError.busy) { try await session.navigate(to: .root) }
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(await session.current == root)
        let second = Task { try await session.navigate(to: RemotePath("wait")) }
        _ = await signals.next()
        await session.disconnect()
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(await !fixture.connected)
        #expect(await session.current == nil)
    }

    @Test func factoryAndTransferNodeRoundTripOnlyThroughChosenFolders() async throws {
        let dir = try RemoteContractTests.fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let drive = dir.appendingPathComponent("synced", isDirectory: true)
        let target = drive.appendingPathComponent("folder", isDirectory: true)
        let downloads = dir.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: false)
        let file = dir.appendingPathComponent("item.txt")
        let payload = Data("local fixture".utf8)
        try payload.write(to: file)

        let session = RemoteSession(kind: .cloudDrive)
        let root = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: drive))
        let folder = try #require(root.entries.first?.path)
        _ = try await session.navigate(to: folder)
        let upload = RemoteTransferNode(session: session, transfer: .upload(file, to: folder))
        let context = NodeContext(operationID: UUID(), report: { _ in }, resolveConflicts: { _ in nil })
        let receipt = try await upload.execute(upload.spec, context: context)
        #expect(receipt.id == context.operationID)
        #expect(receipt.filesDone == 1 && receipt.bytesDone == payload.count)
        #expect(try Data(contentsOf: target.appendingPathComponent("item.txt")) == payload)

        let listing = try await session.navigate(to: folder)
        let item = try #require(listing.entries.first)
        await #expect(throws: RemoteError.conflict) { try await upload.execute(upload.spec, context: context) }
        let download = RemoteTransferNode(session: session, transfer: .download(item, to: downloads))
        await #expect(throws: RemoteError.invalidSettings) {
            try await download.execute(upload.spec, context: context)
        }
        let result = try await download.execute(download.spec, context: context)
        let created = try #require(result.createdURLs.first)
        #expect(created.path == downloads.appendingPathComponent("item.txt").path)
        #expect(try Data(contentsOf: created) == payload)
        await #expect(throws: RemoteError.conflict) {
            try await download.execute(download.spec, context: context)
        }
        _ = try await session.navigate(to: .root)
        await #expect(throws: RemoteError.invalidPath) {
            try await download.execute(download.spec, context: context)
        }
        await #expect(throws: RemoteError.invalidPath) { try await upload.execute(upload.spec, context: context) }
        #expect(try Data(contentsOf: file) == payload)
        await session.disconnect()
    }
}
