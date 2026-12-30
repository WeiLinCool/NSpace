import Darwin
import Foundation
import Testing
@testable import FolderSyncEngine

extension FolderSyncEngineTests {
    enum Stop: CaseIterable, Sendable { case cancel, denied, noSearch }

    @Test(arguments: Stop.allCases)
    func failedStagingCleanupHasLocationAndIdentity(_ stop: Stop) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let target = f.right.appendingPathComponent("file")
        let userName = ".nspace-sync-" + UUID().uuidString
        try f.put("ordinary hidden item", at: f.right.appendingPathComponent(userName))
        try f.put("original", at: target)
        try Data(repeating: 1, count: Handle.chunkSize * 2).write(to: f.left.appendingPathComponent("file"))
        let preview = try await f.compare()
        defer { _ = chmod(f.right.path, 0o700) }
        let receipt = try await Task {
            try await FolderSyncNode.execute(preview, selections: ["file": .leftToRight],
                                             confirmed: true, replaceExisting: true) { event in
                if event.bytesCompleted == Handle.chunkSize {
                    #expect(chmod(f.right.path, stop == .noSearch ? 0 : 0o500) == 0)
                    if stop != .denied { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
        }.value
        try #require(chmod(f.right.path, 0o700) == 0)
        #expect(receipt.cancelled == (stop != .denied))
        #expect(receipt.completed.isEmpty && receipt.bytesCopied == 0)
        #expect(receipt.failures.map(\.path) == ["file"])
        let issue = try #require(receipt.failures.first)
        #expect(issue.side == .right && issue.writeState == .notWritten)
        let cleanup = try #require(issue.cleanupIssue)
        #expect(cleanup.verified == (stop != .noSearch))
        #expect(cleanup.code == EACCES || cleanup.code == EPERM)
        let residue = URL(fileURLWithPath: cleanup.path)
        let name = residue.lastPathComponent
        #expect(try f.text(target) == "original")
        #expect(try Data(contentsOf: residue).count == Handle.chunkSize * (stop == .denied ? 2 : 1))
        let second = try await FolderSyncNode.compare(left: f.right, right: f.left)
        #expect(second.entries.filter(\.isSyncArtifact).map(\.id) == [name])
        #expect(second.entries.first { $0.id == userName }?.difference == .leftOnly)
        // 同一名称被另一文件占用，不得继续根据名字认领。
        try FileManager.default.moveItem(at: residue, to: f.outside.appendingPathComponent("saved"))
        try f.put("user", at: residue)
        let refreshed = try await f.compare()
        let ordinary = try #require(refreshed.entries.first { $0.id == name })
        #expect(!ordinary.isSyncArtifact && ordinary.canSync(.rightToLeft))
        #expect(try f.text(residue) == "user")
    }

    @Test(arguments: [true, false])
    func cancellationNeverUnlinksAnotherObjectAtTheSameName(reuseName: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.put("copy", at: f.left.appendingPathComponent("item"))
        let plan = try await f.compare()
        let receipt = try await Task {
            try await FolderSyncNode.execute(plan, selections: ["item": .leftToRight], confirmed: true) { p in
                guard p.bytesCompleted > 0, p.completed == 0 else { return }
                do {
                    let name = try #require(f.names(f.right).first)
                    let position = f.right.appendingPathComponent(name)
                    try FileManager.default.moveItem(at: position, to: f.outside.appendingPathComponent("moved"))
                    if reuseName { try f.put("personal", at: position) }
                    withUnsafeCurrentTask { $0?.cancel() }
                } catch { Issue.record(error) }
            }
        }.value
        let cleanup = try #require(receipt.failures.first?.cleanupIssue)
        #expect(receipt.cancelled && !cleanup.verified)
        #expect(try f.text(URL(fileURLWithPath: cleanup.path)) == (reuseName ? "personal" : "copy"))
        #expect(try f.text(f.outside.appendingPathComponent("moved")) == "copy")
        let after = try await f.compare()
        #expect(!after.entries.contains { $0.isSyncArtifact })
    }

    @Test(arguments: [true, false])
    func cancelDuringExchangeVerificationFinishesCommit(hasMore: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let bytes = Data(repeating: 8, count: Handle.chunkSize + 1)
        try bytes.write(to: f.right.appendingPathComponent("a"))
        try f.put("old", at: f.left.appendingPathComponent("a"))
        try f.put("later", at: f.left.appendingPathComponent("z"))
        let plan = try await f.compare()
        let choices: [String: FolderSyncDirection] = ["a": .rightToLeft, "z": hasMore ? .leftToRight : .skip]
        let receipt = try await Task {
            try await FolderSyncNode.execute(plan, selections: choices, confirmed: true,
                                             replaceExisting: true) { progress in
                if progress.verifyingReplacement { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }.value
        #expect(receipt.completed == ["a"] && receipt.failures.isEmpty)
        #expect(receipt.selectedCount == (hasMore ? 2 : 1))
        #expect(receipt.cancelled == hasMore)
        #expect(receipt.bytesCopied == bytes.count)
        #expect(try f.names(f.left) == ["a", "z"])
        #expect(try f.names(f.right) == ["a"])
        #expect(try Data(contentsOf: f.left.appendingPathComponent("a")) == bytes)
    }

    @Test func verifiedReplacementRetainsOriginalWhenCleanupDenied() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.put("before", at: f.left.appendingPathComponent("item"))
        try f.put("after", at: f.right.appendingPathComponent("item"))
        let plan = try await f.compare()
        defer { _ = chmod(f.left.path, 0o700) }
        let result = try await FolderSyncNode.execute(plan, selections: ["item": .rightToLeft],
                                                      confirmed: true, replaceExisting: true) { event in
            if event.verifyingReplacement { #expect(chmod(f.left.path, 0o500) == 0) }
        }
        try #require(chmod(f.left.path, 0o700) == 0)
        let issue = try #require(result.failures.first)
        #expect(issue.side == .left && issue.writeState == .replaced)
        #expect(result.bytesCopied == 5)
        guard case .originalRetained(let location) = issue.reason else {
            Issue.record("Missing verified location")
            return
        }
        let saved = URL(fileURLWithPath: location)
        #expect(try f.text(saved) == "before")
        #expect(try f.text(f.left.appendingPathComponent("item")) == "after")
        let again = try await f.compare()
        #expect(again.entries.filter(\.isSyncArtifact).map(\.id) == [saved.lastPathComponent])
    }

    @Test func implicitDirectoryWarningsCountOnlySelectedRows() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = f.left.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try f.put("image", at: source.appendingPathComponent("data"))
        try f.put("notes", at: f.right.appendingPathComponent("notes"))
        let plan = try await f.compare()
        let result = try await FolderSyncNode.execute(
            plan, selections: ["notes": .rightToLeft, "photos": .skip, "photos/data": .leftToRight],
            confirmed: true
        ) { event in
            if event.completed == 2 {
                do { try f.put("late", at: source.appendingPathComponent("later")) }
                catch { Issue.record(error) }
            }
        }
        #expect(result.selectedCount == 2 && result.selectedFailureCount == 0)
        #expect(result.directoryWarningCount == 1)
        #expect(result.completed == ["notes", "photos/data"])
        #expect(result.failures.map(\.path) == ["photos"])
        let issue = try #require(result.failures.first)
        #expect(issue.side == .right && issue.isImplicitParent && issue.directoryMetadataFailed)
        #expect(try f.text(f.right.appendingPathComponent("photos/data")) == "image")
        #expect(try f.text(f.left.appendingPathComponent("notes")) == "notes")
    }

    @Test(arguments: [FolderSyncSide.left, .right])
    func compareUnreadableLeafNamesSideAndHierarchy(_ side: FolderSyncSide) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for root in [f.left, f.right] {
            for name in ["a", "b"] {
                let dir = root.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                try f.put("data", at: dir.appendingPathComponent("same"))
            }
        }
        let path = (side == .left ? f.left : f.right).appendingPathComponent("b/same").path
        try #require(chmod(path, 0) == 0)
        defer { _ = chmod(path, 0o600) }
        let issue = await #expect(throws: FolderSyncError.self) { try await f.compare() }
        #expect(issue?.reason == .system(EACCES))
        #expect(issue?.path == "b/same" && issue?.side == side)
    }
}
