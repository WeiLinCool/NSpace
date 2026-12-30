import Foundation
import NSpaceContracts
import Synchronization
import Testing
@testable import RemoteLocations

@Suite struct CloudDriveIdentityTests {
    private func execute(_ transfer: RemoteTransferNode.Transfer, in session: RemoteSession,
                         report: @escaping @Sendable (NodeEvent) -> Void = { _ in }) async throws -> OperationReceipt {
        let node = RemoteTransferNode(session: session, transfer: transfer)
        let context = NodeContext(operationID: UUID(), report: report, resolveConflicts: { _ in nil })
        return try await node.execute(node.spec, context: context)
    }

    @Test(arguments: [true, false])
    func replacedFolderCannotReceiveOrSupplyFiles(nested: Bool) async throws {
        let fixture = try RemoteContractTests.fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent("drive", isDirectory: true)
        let folder = nested ? root.appendingPathComponent("child", isDirectory: true) : root
        let moved = fixture.appendingPathComponent("moved", isDirectory: true)
        let source = fixture.appendingPathComponent("source")
        let target = folder.appendingPathComponent("item")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: target)
        try Data([2]).write(to: source)

        let session = RemoteSession(kind: .cloudDrive)
        var listing = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: root))
        if nested { listing = try await session.navigate(to: RemotePath("child")) }
        let old = try #require(listing.entries.first)
        try fm.moveItem(at: folder, to: moved)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([3]).write(to: target)

        await #expect(throws: RemoteError.invalidPath) {
            try await execute(.download(old, to: fixture), in: session)
        }
        await #expect(throws: RemoteError.invalidPath) {
            try await execute(.upload(source, to: listing.path), in: session)
        }
        #expect(try fm.contentsOfDirectory(atPath: moved.path) == ["item"])
        #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["item"])
        #expect(!fm.fileExists(atPath: fixture.appendingPathComponent("item").path))
        #expect(try Data(contentsOf: target) == Data([3]))
        if nested {
            // A deliberate refresh allows a fresh selection in the new directory.
            let refreshed = try await session.navigate(to: listing.path)
            let item = try #require(refreshed.entries.first)
            let result = try await execute(.download(item, to: fixture), in: session)
            #expect(try Data(contentsOf: #require(result.createdURLs.first)) == Data([3]))
        } else {
            await #expect(throws: RemoteError.invalidPath) { try await session.navigate(to: .root) }
        }
        await session.disconnect()
    }

    @Test func sameNameReplacementInvalidatesSelectionAndUnsafeNamesAreCounted() async throws {
        let fixture = try RemoteContractTests.fixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent("drive", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for name in ["a%2fb", "value%00", "test%5C", "x\\y"] {
            try Data().write(to: root.appendingPathComponent(name, isDirectory: false))
        }
        let session = RemoteSession(kind: .cloudDrive)
        let listing = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: root))
        #expect(listing.entries.isEmpty && listing.omittedCount == 4)
        let source = root.appendingPathComponent("normal")
        try Data([1]).write(to: source)
        let updated = try await session.navigate(to: .root)
        #expect(updated.entries.map(\.name) == ["normal"] && updated.omittedCount == 4)
        let selected = try #require(updated.entries.first)
        try Data([2]).write(to: source, options: .atomic)
        await #expect(throws: RemoteError.invalidPath) {
            try await execute(.download(selected, to: fixture), in: session)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.path) == ["drive"])
        await session.disconnect()
    }

    @Test func uploadRejectsSourceReplacedAfterScan() async throws {
        let fixture = try RemoteContractTests.fixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent("drive", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let session = RemoteSession(kind: .cloudDrive)
        _ = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: root))
        let source = fixture.appendingPathComponent("source")
        try Data([1]).write(to: source)
        await #expect(throws: RemoteError.localIO) {
            try await execute(.upload(source, to: .root), in: session) { event in
                if case .scanTotals = event {
                    do { try Data([2]).write(to: source, options: .atomic) }
                    catch { Issue.record(error) }
                }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(try Data(contentsOf: source) == Data([2]))
        await session.disconnect()
    }

    @Test func inPlaceGrowthCorrectsTotalsBeforeReportingCompletion() async throws {
        let fixture = try RemoteContractTests.fixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent("drive", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("item")
        try Data([1]).write(to: source)
        let session = RemoteSession(kind: .cloudDrive)
        let listing = try await session.connect(RemoteSettings(kind: .cloudDrive, endpoint: root))
        let entry = try #require(listing.entries.first)
        let payload = Data("changed".utf8)
        let handle = try FileHandle(forWritingTo: source)
        try handle.write(contentsOf: payload)
        try handle.close()
        let counts = Mutex<[Int64]>([])
        let receipt = try await execute(.download(entry, to: fixture), in: session) { event in
            switch event {
            case let .scanTotals(_, total): counts.withLock { $0.append(total) }
            case let .progress(_, done, _): counts.withLock { $0.append(done) }
            }
        }
        #expect(counts.withLock { $0 } == [1, 7, 7])
        #expect(receipt.bytesDone == 7)
        #expect(try Data(contentsOf: #require(receipt.createdURLs.first)) == payload)
        await session.disconnect()
    }
}
