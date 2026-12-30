import Foundation
import NSpaceContracts
import Testing
@testable import RemoteLocations

@Suite struct RemoteTransferRegressionTests {
    @Test func selectionReplacedDuringProviderPreflightNeverStartsWriting() async throws {
        let root = try RemoteContractTests.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let chosen = root.appendingPathComponent("chosen", isDirectory: true)
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false)
        let path = try RemotePath("item")
        await #expect(throws: RemoteError.invalidPath) {
            try await RemoteLocalFiles.receiving(path, to: chosen) {
                try FileManager.default.moveItem(at: chosen, to: moved)
                try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false)
                return try await RemoteLocalFiles.download(path, to: chosen) { _ in
                    Issue.record("wrote to a different folder")
                }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: moved.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: chosen.path).isEmpty)
    }

    @Test(arguments: [false, true])
    func movedDestinationFailsBeforeCommit(recreate: Bool) async throws {
        let root = try RemoteContractTests.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let chosen = root.appendingPathComponent("chosen", isDirectory: true)
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        let item = chosen.appendingPathComponent("item")
        let other = Data("unrelated".utf8)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false)
        await #expect(throws: RemoteError.invalidPath) {
            try await RemoteLocalFiles.download(RemotePath("item"), to: chosen) { temporary in
                try Data("abc".utf8).write(to: temporary, options: .withoutOverwriting)
                try FileManager.default.moveItem(at: chosen, to: moved)
                if recreate {
                    try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false)
                    try other.write(to: item, options: .withoutOverwriting)
                }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: moved.path).isEmpty)
        if recreate {
            #expect(try FileManager.default.contentsOfDirectory(atPath: chosen.path) == ["item"])
            #expect(try Data(contentsOf: item) == other)
        } else {
            #expect(!FileManager.default.fileExists(atPath: chosen.path))
        }
    }

    @Test func pathChangedAfterCommitFollowsPublishedFile() async throws {
        let root = try RemoteContractTests.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let chosen = root.appendingPathComponent("chosen", isDirectory: true)
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false)
        let path = try RemotePath("item")
        let result = try await RemoteLocalFiles.receiving(path, to: chosen) {
            let url = try await RemoteLocalFiles.download(path, to: chosen) { temporary in
                try Data("abc".utf8).write(to: temporary, options: .withoutOverwriting)
            }
            try FileManager.default.moveItem(at: chosen, to: moved)
            try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false)
            try Data("unrelated".utf8).write(to: url, options: .withoutOverwriting)
            throw CancellationError()
        }
        #expect(result.bytes == 3)
        #expect(try Data(contentsOf: result.url) == Data("abc".utf8))
        #expect(try Data(contentsOf: chosen.appendingPathComponent("item")) == Data("unrelated".utf8))
    }

    @Test func twoConcurrentDownloadsNeverReplaceOrLeaveStaging() async throws {
        let root = try RemoteContractTests.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try RemotePath("same")
        let jobs = [UInt8(1), 2].map { byte in
            Task {
                _ = try await RemoteLocalFiles.download(path, to: root) { temporary in
                    try Data([byte]).write(to: temporary, options: .withoutOverwriting)
                }
                return byte
            }
        }
        var winners = [UInt8]()
        for job in jobs {
            do { winners.append(try await job.value) }
            catch RemoteError.conflict {}
        }
        #expect(winners.count == 1)
        #expect(try Data(contentsOf: root.appendingPathComponent("same")) == Data(winners))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["same"])
    }

    @Test func snapshotRejectsSameLengthReplacementAndPreservesExistingFile() async throws {
        let root = try RemoteContractTests.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("input")
        try Data([1, 2]).write(to: source)
        let original = try RemoteLocalFiles.uploadInfo(source)
        try Data([3, 4]).write(to: source, options: .atomic)
        await #expect(throws: RemoteError.localIO) {
            try await RemoteLocalFiles.uploadSnapshot(source, expected: original) { _ in
                Issue.record("sent a replacement instead of the user's selection")
            }
        }
        #expect(try Data(contentsOf: source) == Data([3, 4]))
    }
}
