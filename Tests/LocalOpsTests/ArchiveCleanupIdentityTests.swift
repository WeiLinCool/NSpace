import Foundation
import NSpaceContracts
import Testing
@testable import LocalOps

struct ArchiveCleanupIdentityTests {
    @Test func replacementBetweenMovesNeverReachesTrash() throws {
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-cleanup-\(UUID())", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let a = root.appendingPathComponent("a.zip"), b = root.appendingPathComponent("b.zip")
        for source in [a, b] { try Data("old".utf8).write(to: source) }
        let spec = OperationSpec(kind: .trash, sources: [a, b], validateSource: { source in
            guard try Data(contentsOf: source) == Data("old".utf8) else { throw CocoaError(.fileReadUnknown) }
        })
        let context = NodeContext(operationID: UUID(), report: { _ in }, resolveConflicts: { _ in nil })
        try spec.validateSources()
        var attempted: [URL] = []
        let receipt = try LocalOpsNode().trashEntries(spec, context: context, started: Date()) { source in
            attempted.append(source)
            try Data("new".utf8).write(to: b, options: .atomic)
            return root.appendingPathComponent("fake-trash")
        }
        #expect(attempted == [a])
        #expect(receipt.trashedItems.map(\.original) == [a])
        #expect(receipt.failures.map(\.url) == [b])
        #expect(try Data(contentsOf: b) == Data("new".utf8))
    }
}
