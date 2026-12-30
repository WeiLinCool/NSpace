import Foundation
import LocalOps
import NSpaceContracts
import Testing

struct SingleRenameNodeTests {
    private static func inode(_ url: URL) throws -> ino_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileNoSuchFile) }
        return info.st_ino
    }

    @Test(arguments: ["edited.txt", "Note.txt"])
    func replacementAfterScanIsRejected(_ name: String) async throws {
        let root = URL.temporaryDirectory.appending(path: "nspace-uitest-rename-node-\(UUID())", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("note.txt")
        let parked = root.appendingPathComponent("parked.txt")
        let other = root.appendingPathComponent("other.txt")
        try Data("old".utf8).write(to: source)
        try Data("new".utf8).write(to: other)
        let original = try Self.inode(source), replacement = try Self.inode(other)
        try #require(original != replacement)
        let spec = OperationSpec(kind: .rename, sources: [source], newName: name) { url in
            guard try Self.inode(url) == original else { throw CocoaError(.fileReadUnknown) }
        }
        let context = NodeContext(operationID: UUID(), report: { event in
            guard case .scanTotals = event else { return }
            do {
                try FileManager.default.moveItem(at: source, to: parked)
                try FileManager.default.moveItem(at: other, to: source)
            } catch { Issue.record(error) }
        }, resolveConflicts: { _ in nil })
        try spec.validateSources()
        await #expect(throws: (any Error).self) {
            _ = try await LocalOpsNode().execute(spec, context: context)
        }
        #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == ["note.txt", "parked.txt"])
        #expect(try Self.inode(parked) == original)
        #expect(try Data(contentsOf: parked) == Data("old".utf8))
        #expect(try Self.inode(source) == replacement)
        #expect(try Data(contentsOf: source) == Data("new".utf8))
    }
}
