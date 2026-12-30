import ArchiveEngine
import Darwin
import Foundation
import NSpaceContracts
import Testing

/// 创建命令后再改变文件，执行时不得把替代物当作排队时的输入。
@Suite struct ArchiveQueueValidationTests {
    private struct Changed: ClassifiedError, LocalizedError {
        let errorClass = ErrorClass.external
        var localizedDescription: String { "排队时的源已变化" }
        var errorDescription: String? { localizedDescription }
    }

    @Test(arguments: ["original", "replaced", "directory", "link", "afterScan", "beforePublish", "legacy"])
    func queuedExtraction(change: String) async throws {
        let f = try ArchiveBrowsingTests.Fixture()
        let source = f.url("same.zip"), alternate = f.url("other.zip"), out = f.out
        try f.write("output/keep")
        try f.write("value", Data("old".utf8))
        try f.run("zip", ["-0qX", "same.zip", "value"])
        try f.write("value", Data("new".utf8))
        try f.run("zip", ["-0qX", "other.zip", "value"])
        let old = try Data(contentsOf: source), new = try Data(contentsOf: alternate)
        try #require(old.count == new.count && old != new)
        var before = stat()
        try #require(lstat(source.path, &before) == 0)
        let device = before.st_dev, inode = before.st_ino
        let validate: @Sendable (URL) throws -> Void = { url in
            var now = stat()
            guard url == source, lstat(url.path, &now) == 0, now.st_mode & S_IFMT == S_IFREG,
                  now.st_dev == device, now.st_ino == inode, now.st_size == old.count else { throw Changed() }
            if change == "beforePublish" {
                let names = try FileManager.default.contentsOfDirectory(atPath: out.path)
                if names.contains(where: { $0.hasPrefix(".nspace-extract-") }) { throw Changed() }
            }
        }
        let spec = OperationSpec(kind: .extract, sources: [source], archiveOptions: .init(extractInto: out),
                                 validateSource: change == "legacy" ? nil : validate)
        let fm = FileManager.default
        switch change {
        case "replaced", "legacy":
            try new.write(to: source, options: .atomic)
        case "directory", "link":
            try fm.moveItem(at: source, to: f.url("preserved.zip"))
            if change == "link" { try fm.createSymbolicLink(at: source, withDestinationURL: alternate) }
            else { try f.write("same.zip/sentinel") }
        default: break
        }
        let context = NodeContext(operationID: UUID(), report: { event in
            if case .scanTotals = event, change == "afterScan" {
                try? new.write(to: source, options: .atomic)
            }
        }, resolveConflicts: { _ in nil })
        let receipt = try await ArchiveEngineNode().execute(spec, context: context)
        #expect(receipt.id == context.operationID)
        if change == "original" || change == "legacy" {
            #expect(receipt.failures.isEmpty && receipt.filesDone == 1)
            #expect(receipt.createdURLs.map(\.lastPathComponent) == ["value"])
            #expect(try Data(contentsOf: f.url("output/value")) == Data((change == "legacy" ? "new" : "old").utf8))
        } else {
            #expect(receipt.filesDone == 0 && receipt.bytesDone == 0 && receipt.createdURLs.isEmpty)
            let failure = try #require(receipt.failures.first)
            #expect(failure.url == source && failure.errorClass == .external && !failure.message.isEmpty)
            #expect(try f.contents(out) == ["keep"])
        }
        #expect(try Data(contentsOf: alternate) == new)
        #expect(try Data(contentsOf: f.url("output/keep")) == Data("hello".utf8))
        if change == "link" || change == "directory" {
            #expect(try Data(contentsOf: f.url("preserved.zip")) == old)
            if change == "link" { #expect(try fm.destinationOfSymbolicLink(atPath: source.path) == alternate.path) }
            else { #expect(try f.contents(source) == ["sentinel"]) }
        } else {
            let unchanged = change == "original" || change == "beforePublish"
            #expect(try Data(contentsOf: source) == (unchanged ? old : new))
        }
    }
}
