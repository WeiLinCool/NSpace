import BatchRename
import Foundation
import NSpaceContracts
import Testing

struct BatchRenameIdentityTests {
    private func makeFiles(_ dir: URL) throws -> [URL] {
        try ["one", "two"].map { name in
            let file = dir.appendingPathComponent(name + ".txt")
            try Data(name.utf8).write(to: file)
            return file
        }
    }

    private static func replace(_ url: URL) throws {
        let fm = FileManager.default
        let date = try fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        try fm.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent("saved"))
        try Data("new".utf8).write(to: url)
        if let date { try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path) }
    }

    private func checkRefusal(_ spec: OperationSpec, at url: URL,
                              context: NodeContext = BatchRenameTests.context()) async {
        do {
            _ = try await BatchRenameNode().execute(spec, context: context)
            Issue.record("A stale batch returned a success receipt")
        } catch let error as BatchRenameError {
            #expect(error.errorClass == .external)
            #expect(error.path == url.path)
        } catch {
            Issue.record(error)
        }
    }

    @Test(arguments: [true, false])
    func revalidateSecondRowEvenIfNameIsUnchanged(renameSecond: Bool) async throws {
        let dir = try BatchRenameTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = try makeFiles(dir)
        let selection = BatchRenameSelection(sources: files)
        let pairs = files.prefix(renameSecond ? 2 : 1).map { RenamePair(source: $0, newName: "B-" + $0.lastPathComponent) }
        let spec = BatchRenamePlan(pairs: pairs, selection: selection).operation
        try spec.validateSources()
        // 在扫描之后、暂存第一项之前替换第二项。
        let context = NodeContext(operationID: UUID(), report: { event in
            if case .scanTotals = event {
                do { try Self.replace(files[1]) } catch { Issue.record(error) }
            } else { Issue.record("Unexpected progress for a stale batch") }
        }, resolveConflicts: { _ in nil })
        await checkRefusal(spec, at: files[1], context: context)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["one.txt", "saved", "two.txt"])
        #expect(try String(contentsOf: files[0], encoding: .utf8) == "one")
        #expect(try String(contentsOf: files[1], encoding: .utf8) == "new")
        #expect(try String(contentsOf: dir.appendingPathComponent("saved"), encoding: .utf8) == "two")
    }

    @Test(arguments: [true, false])
    func undoUsesForwardIdentityEvenBeforeUndoRegistration(replaceBeforeRegistration: Bool) async throws {
        let dir = try BatchRenameTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = try makeFiles(dir)
        let plan = BatchRenamePlan(pairs: files.map { RenamePair(source: $0, newName: "B-" + $0.lastPathComponent) })
        let receipt = try await BatchRenameNode().execute(plan.operation, context: BatchRenameTests.context())
        let second = dir.appendingPathComponent("B-two.txt")
        if replaceBeforeRegistration { try Self.replace(second) }
        let undo = plan.reversed(for: receipt.renamedItems)
        if !replaceBeforeRegistration { try Self.replace(second) }
        await checkRefusal(undo.operation, at: second)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["B-one.txt", "B-two.txt", "saved"])
        #expect(try String(contentsOf: dir.appendingPathComponent("B-one.txt"), encoding: .utf8) == "one")
        #expect(try String(contentsOf: second, encoding: .utf8) == "new")
        #expect(try String(contentsOf: dir.appendingPathComponent("saved"), encoding: .utf8) == "two")
    }

    @Test func cycleAndUndoCarryIdentitiesWithTheItems() async throws {
        let dir = try BatchRenameTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = try makeFiles(dir) + [dir.appendingPathComponent("three.txt")]
        try Data("three".utf8).write(to: files[2])
        let plan = BatchRenamePlan(pairs: zip(files, [files[1], files[2], files[0]]).map {
            RenamePair(source: $0, newName: $1.lastPathComponent)
        })
        let receipt = try await BatchRenameNode().execute(plan.operation, context: BatchRenameTests.context())
        #expect(try files.map { try String(contentsOf: $0, encoding: .utf8) } == ["three", "one", "two"])
        let undo = plan.reversed(for: receipt.renamedItems)
        let restored = try await BatchRenameNode().execute(undo.operation, context: BatchRenameTests.context())
        #expect(restored.filesDone == 3)
        #expect(try files.map { try String(contentsOf: $0, encoding: .utf8) } == ["one", "two", "three"])
    }

    @Test func rollbackLeavesSubstitutedDestinationAlone() async throws {
        let dir = try BatchRenameTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = try makeFiles(dir)
        let plan = BatchRenamePlan(pairs: files.map { RenamePair(source: $0, newName: "B-" + $0.lastPathComponent) })
        let firstDestination = dir.appendingPathComponent("B-one.txt")
        let context = NodeContext(operationID: UUID(), report: { event in
            guard case .progress(1, _, _) = event else { return }
            do { try Self.replace(firstDestination) } catch { Issue.record(error) }
        }, resolveConflicts: { _ in nil })
        await checkRefusal(plan.operation, at: firstDestination, context: context)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["B-one.txt", "saved", "two.txt"])
        #expect(try String(contentsOf: firstDestination, encoding: .utf8) == "new")
        #expect(try String(contentsOf: files[1], encoding: .utf8) == "two")
        #expect(try String(contentsOf: dir.appendingPathComponent("saved"), encoding: .utf8) == "one")
    }

    @Test func replacementLinkToSameTargetIsAnotherEntry() async throws {
        let dir = try BatchRenameTests.tempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let files = try makeFiles(dir)
        let link = dir.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: files[0])
        let plan = BatchRenamePlan(pairs: [.init(source: link, newName: "B-link")])
        try fm.moveItem(at: link, to: dir.appendingPathComponent("saved"))
        try fm.createSymbolicLink(at: link, withDestinationURL: files[0])
        await checkRefusal(plan.operation, at: link)
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == files[0].path)
    }
}
