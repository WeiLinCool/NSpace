import Foundation
import NSpaceContracts
import Testing
import Transfer

extension TransferTests {
    /// B1：还原时原目录连「a 2」也可能已被占用，必须直接回到原名。
    @Test func keepBothMoveRoundTripsActualNames() async throws {
        let src = try Self.tempDir(), dst = try Self.tempDir()
        defer { for dir in [src, dst] { try? FileManager.default.removeItem(at: dir) } }
        let a = src.appendingPathComponent("a.txt"), old = dst.appendingPathComponent("a.txt")
        let landed = dst.appendingPathComponent("a 2.txt"), occupied = src.appendingPathComponent("a 2.txt")
        try Data("NEW".utf8).write(to: a)
        try Data("OLD".utf8).write(to: old)
        try Data("OTHER".utf8).write(to: occupied)

        let receipt = try await TransferNode().execute(
            OperationSpec(kind: .move, sources: [a], destination: dst),
            context: Self.makeContext { _ in [a: .keepBoth] })
        #expect(receipt.createdURLs == [landed])
        #expect(receipt.transferredItems == [TransferredItem(source: a, destination: landed)])
        #expect(try Data(contentsOf: landed) == Data("NEW".utf8))
        let item = try #require(receipt.transferredItems.first)
        let undo = try await TransferNode().execute(
            OperationSpec(kind: .move, sources: [item.destination],
                          destination: item.source.deletingLastPathComponent(), newName: item.source.lastPathComponent),
            context: Self.makeContext())
        #expect(undo.transferredItems == [TransferredItem(source: landed, destination: a)])
        #expect(try Data(contentsOf: a) == Data("NEW".utf8))
        #expect(try Data(contentsOf: old) == Data("OLD".utf8))
        #expect(try Data(contentsOf: occupied) == Data("OTHER".utf8))
    }

    /// B3/B6：面板等待时目标消失也要兑现跳过，未给决议同样按跳过处理。
    @Test(arguments: [false, true])
    func skipIsBindingEvenWhenTargetLeaves(mixed: Bool) async throws {
        let src = try Self.tempDir(), dst = try Self.tempDir()
        defer { for dir in [src, dst] { try? FileManager.default.removeItem(at: dir) } }
        let a = src.appendingPathComponent("a"), b = src.appendingPathComponent("b")
        let old = dst.appendingPathComponent("a"), away = dst.appendingPathComponent("away")
        try Data("NEW".utf8).write(to: a)
        try Data("OLD".utf8).write(to: old)
        try Data("B".utf8).write(to: b)
        let receipt = try await TransferNode().execute(
            OperationSpec(kind: .move, sources: mixed ? [a, b] : [a], destination: dst),
            context: Self.makeContext { _ in
                do { try FileManager.default.moveItem(at: old, to: away) }
                catch { Issue.record(error) }
                return mixed ? [:] : [a: .skip]
            })
        #expect(receipt.skippedSources == [a])
        #expect(receipt.failures.isEmpty)
        #expect(receipt.transferredItems.map(\.source) == (mixed ? [b] : []))
        #expect(receipt.filesDone == (mixed ? 1 : 0))
        #expect(receipt.bytesDone == (mixed ? 1 : 0))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(try Data(contentsOf: a) == Data("NEW".utf8))
        #expect(try Data(contentsOf: away) == Data("OLD".utf8))
    }

    /// B5：第二项源消失不能吞掉第一项的凭证，更不能先删掉第二项目标。
    @Test(arguments: [false, true])
    func missingSourceDuringArbitrationRetainsPartialReceipt(reoccupied: Bool) async throws {
        let src = try Self.tempDir(), dst = try Self.tempDir()
        defer { for dir in [src, dst] { try? FileManager.default.removeItem(at: dir) } }
        let a = src.appendingPathComponent("a"), b = src.appendingPathComponent("b")
        let moved = dst.appendingPathComponent("a"), old = dst.appendingPathComponent("b")
        try Data("ONE".utf8).write(to: a)
        try Data("TWO".utf8).write(to: b)
        try Data("OLD".utf8).write(to: old)
        let receipt = try await TransferNode().execute(
            OperationSpec(kind: .move, sources: [a, b], destination: dst),
            context: Self.makeContext { _ in
                do {
                    try FileManager.default.moveItem(at: b, to: src.appendingPathComponent("away"))
                    if reoccupied { try Data("OTHER".utf8).write(to: b) }
                } catch { Issue.record(error) }
                return [b: .replace]
            })
        #expect(receipt.transferredItems == [TransferredItem(source: a, destination: moved)])
        #expect(receipt.createdURLs == [moved])
        #expect(receipt.failures.map(\.url) == [b])
        #expect(receipt.filesDone == 1 && receipt.bytesDone == 3)
        #expect(try Data(contentsOf: moved) == Data("ONE".utf8))
        if reoccupied { #expect(try Data(contentsOf: b) == Data("OTHER".utf8)) }
        #expect(try Data(contentsOf: old) == Data("OLD".utf8))
    }

    @Test(arguments: [OperationSpec.Kind.copy, .move])
    func replaceDoesNotAuthorizeNewOccupant(kind: OperationSpec.Kind) async throws {
        let src = try Self.tempDir(), dst = try Self.tempDir()
        defer { for dir in [src, dst] { try? FileManager.default.removeItem(at: dir) } }
        let a = src.appendingPathComponent("a"), target = dst.appendingPathComponent("a")
        try Data("NEW".utf8).write(to: a)
        try Data("OLD".utf8).write(to: target)
        let receipt = try await TransferNode().execute(
            OperationSpec(kind: kind, sources: [a], destination: dst),
            context: Self.makeContext { _ in
                do {
                    try FileManager.default.moveItem(at: target, to: dst.appendingPathComponent("away"))
                    try Data("OTHER".utf8).write(to: target)
                } catch { Issue.record(error) }
                return [a: .replace]
            })
        #expect(receipt.transferredItems.isEmpty)
        #expect(receipt.failures.map(\.url) == [a])
        #expect(try Data(contentsOf: target) == Data("OTHER".utf8))
        #expect(try Data(contentsOf: a) == Data("NEW".utf8))
    }

    @Test(arguments: [OperationSpec.Kind.copy, .move])
    func lateCollisionAfterPlanningKeepsBothFiles(kind: OperationSpec.Kind) async throws {
        let src = try Self.tempDir(), dst = try Self.tempDir()
        defer { for dir in [src, dst] { try? FileManager.default.removeItem(at: dir) } }
        let a = src.appendingPathComponent("a"), b = src.appendingPathComponent("b")
        let target = dst.appendingPathComponent("b")
        try Data("A".utf8).write(to: a)
        try Data("B".utf8).write(to: b)
        let context = NodeContext(operationID: UUID(), report: { event in
            if case .progress(1, _, _) = event {
                do { try Data("OTHER".utf8).write(to: target, options: .withoutOverwriting) }
                catch { Issue.record(error) }
            }
        }, resolveConflicts: { _ in [:] })
        let receipt = try await TransferNode().execute(
            OperationSpec(kind: kind, sources: [a, b], destination: dst), context: context)
        #expect(receipt.transferredItems.map(\.source) == [a])
        #expect(receipt.failures.map(\.url) == [b])
        #expect(try Data(contentsOf: target) == Data("OTHER".utf8))
        #expect(try Data(contentsOf: b) == Data("B".utf8))
    }

    @Test func cancellingConflictLeavesEntireBatchIntact() async throws {
        let src = try Self.tempDir(), dst = try Self.tempDir()
        defer { for dir in [src, dst] { try? FileManager.default.removeItem(at: dir) } }
        let a = src.appendingPathComponent("a"), b = src.appendingPathComponent("b")
        let old = dst.appendingPathComponent("b")
        try Data("A".utf8).write(to: a)
        try Data("B".utf8).write(to: b)
        try Data("OLD".utf8).write(to: old)
        await #expect(throws: CancellationError.self) {
            try await TransferNode().execute(
                OperationSpec(kind: .move, sources: [a, b], destination: dst),
                context: Self.makeContext { _ in nil })
        }
        #expect(try Data(contentsOf: a) == Data("A".utf8))
        #expect(try Data(contentsOf: b) == Data("B".utf8))
        #expect(try Data(contentsOf: old) == Data("OLD".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dst.path) == ["b"])
    }

    @Test func cancellationAfterFirstMovePreservesReceiptAndStopsBatch() async throws {
        let src = try Self.tempDir(), dst = try Self.tempDir()
        defer { for dir in [src, dst] { try? FileManager.default.removeItem(at: dir) } }
        let a = src.appendingPathComponent("a"), b = src.appendingPathComponent("b")
        try Data("A".utf8).write(to: a)
        try Data("B".utf8).write(to: b)
        let context = NodeContext(operationID: UUID(), report: { event in
            if case .progress(1, _, _) = event { withUnsafeCurrentTask { $0?.cancel() } }
        }, resolveConflicts: { _ in [:] })
        let receipt = try await Task {
            try await TransferNode().execute(.init(kind: .move, sources: [a, b], destination: dst), context: context)
        }.value
        #expect(receipt.transferredItems.map(\.source) == [a])
        #expect(receipt.wasCancelled)
        #expect(receipt.failures.isEmpty && receipt.skippedSources.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dst.appendingPathComponent("b").path))
        #expect(try Data(contentsOf: dst.appendingPathComponent("a")) == Data("A".utf8))
        #expect(try Data(contentsOf: b) == Data("B".utf8))
    }

    @Test func twoReplacementsDoNotClobberFirstLanding() async throws {
        let src = try Self.tempDir(), dst = try Self.tempDir()
        defer { for dir in [src, dst] { try? FileManager.default.removeItem(at: dir) } }
        try FileManager.default.createDirectory(at: src.appendingPathComponent("other"), withIntermediateDirectories: false)
        let a = src.appendingPathComponent("a"), b = src.appendingPathComponent("other/a")
        let first = dst.appendingPathComponent("a"), second = dst.appendingPathComponent("a 2")
        try Data("A".utf8).write(to: a)
        try Data("B".utf8).write(to: b)
        try Data("OLD".utf8).write(to: first)
        let receipt = try await TransferNode().execute(
            .init(kind: .move, sources: [a, b], destination: dst),
            context: Self.makeContext { _ in [a: .replace, b: .replace] })
        #expect(receipt.transferredItems.map(\.destination) == [first, second])
        #expect(try Data(contentsOf: first) == Data("A".utf8))
        #expect(try Data(contentsOf: second) == Data("B".utf8))
    }

    @Test func mergeDoesNotDiscardChangedTargetChildDuringCopy() async throws {
        let src = try Self.tempDir(), dst = try Self.tempDir()
        defer { for dir in [src, dst] { try? FileManager.default.removeItem(at: dir) } }
        let a = src.appendingPathComponent("d"), target = dst.appendingPathComponent("d")
        for dir in [a, target] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
        let child = target.appendingPathComponent("other")
        try Data("OLD".utf8).write(to: child)
        try Data("A".utf8).write(to: a.appendingPathComponent("a"))
        let context = NodeContext(operationID: UUID(), report: { event in
            if case .progress(1, _, _) = event {
                do { try Data("CHANGED".utf8).write(to: child) } catch { Issue.record(error) }
            }
        }, resolveConflicts: { _ in [a: .mergeFolders] })
        let receipt = try await TransferNode().execute(.init(kind: .move, sources: [a], destination: dst), context: context)
        #expect(receipt.failures.map(\.url) == [a])
        #expect(receipt.transferredItems.isEmpty && receipt.filesDone == 0 && receipt.bytesDone == 0)
        #expect(try Data(contentsOf: child) == Data("CHANGED".utf8))
        #expect(try Data(contentsOf: a.appendingPathComponent("a")) == Data("A".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dst.path) == ["d"])
    }
}
