import Foundation
import Testing
import BatchRename
import NSpaceContracts

struct BatchRenameBoundaryTests {
    @Test func fullWidthSequenceAndOverflow() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-seq-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = ["a.txt", "b.txt", "c.txt"].map { dir.appendingPathComponent($0) }
        for url in urls { try Data().write(to: url) }
        func sequence(_ start: Int, _ step: Int = 1) -> [BatchRenamePreview] {
            BatchRenamePlanner.preview(sources: urls,
                rule: .numberSequence(base: "", start: start, step: step, padding: 3, position: .replace))
        }
        #expect(sequence(2_147_483_647).map(\.newName) == ["2147483647.txt", "2147483648.txt", "2147483649.txt"])
        #expect(sequence(20_261_230_001).first?.newName == "20261230001.txt")
        #expect(sequence(Int.max).map(\.isValid) == [true, false, false])
        #expect(sequence(0, Int.max).map(\.isValid) == [true, true, false])
        #expect(sequence(-1).first?.newName == "-01.txt")
    }

    @Test func invalidNamesAreRejectedBeforeAnyRename() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-names-\(UUID())")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("abc.txt")
        try Data("original".utf8).write(to: file)
        func rename(_ prefix: String) -> BatchRenamePreview {
            BatchRenamePlanner.preview(sources: [file], rule: .addAffix(prefix: prefix, suffix: ""))[0]
        }
        #expect(rename(String(repeating: "a", count: 248)).isValid)
        #expect(rename(String(repeating: "文", count: 100)).isValid)
        for prefix in [String(repeating: "a", count: 249), String(repeating: "𠮷", count: 125), "x\0", "/\u{301}"] {
            let row = rename(prefix)
            #expect(!row.isValid)
            let spec = OperationSpec(kind: .batchRename, sources: [file],
                                     renamePairs: [.init(source: file, newName: row.newName)])
            let context = NodeContext(operationID: UUID(), report: { _ in }, resolveConflicts: { _ in nil })
            do {
                _ = try await BatchRenameNode().execute(spec, context: context)
                Issue.record("invalid name accepted")
            } catch let error as BatchRenameError {
                #expect(error.errorClass == .logic)
            }
            #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["abc.txt"])
            #expect(try Data(contentsOf: file) == Data("original".utf8))
        }
    }
}
