import Darwin
@testable import FolderSyncEngine
import Foundation
import NSpaceContracts
import Synchronization
import Testing

private var fm: FileManager { .default }

struct Fixture: Sendable {
    let base: URL
    var left: URL { base.appendingPathComponent("left") }
    var right: URL { base.appendingPathComponent("right") }
    var outside: URL { base.appendingPathComponent("outside") }

    init() throws {
        base = fm.temporaryDirectory.appendingPathComponent("nspace-uitest-sync-\(UUID())")
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        do {
            for url in [left, right, outside] {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
            }
        } catch {
            cleanup()
            throw error
        }
    }

    func cleanup() {
        do { try fm.removeItem(at: base) }
        catch { Issue.record("无法清理测试夹具 \(base.path) — \(error)") }
    }

    func compare() async throws -> FolderSyncPreview {
        try await FolderSyncNode.compare(left: left, right: right)
    }

    func names(_ url: URL) throws -> [String] {
        try fm.contentsOfDirectory(atPath: url.path).sorted()
    }

    func put(_ text: String, at url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    func text(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    func capture(_ url: URL, in directory: Handle) throws -> Record {
        let name = url.lastPathComponent
        var record = try #require(try directory.lookup(name))
        record.digest = try directory.file(name, expecting: record).digest(name, expected: record)
        return record
    }
}

@Suite struct FolderSyncEngineTests {
    @Test func recursiveMixedSelectionsAndRepeat() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let deep = f.left.appendingPathComponent("a/b")
        let empty = f.right.appendingPathComponent("empty")
        for dir in [deep, empty] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try f.put("abc", at: deep.appendingPathComponent(".hidden"))
        try f.put("no", at: deep.appendingPathComponent("skip"))
        try f.put("xyz", at: f.right.appendingPathComponent("other"))
        let plan = try await f.compare()
        #expect(plan.entries.map(\.id) == ["a", "a/b", "a/b/.hidden", "a/b/skip", "empty", "other"])
        #expect(try f.names(f.left) == ["a"])
        #expect(try f.names(f.right) == ["empty", "other"])

        let choices: [String: FolderSyncDirection] = [
            "a/b/.hidden": .leftToRight, "a/b/skip": .skip, "empty": .rightToLeft, "other": .rightToLeft
        ]
        let log = Mutex<[FolderSyncProgress]>([])
        let result = try await FolderSyncNode.execute(plan, selections: choices, confirmed: true) { p in
            log.withLock { $0.append(p) }
        }
        #expect(result.failures.isEmpty)
        #expect(result.skipped.isEmpty)
        #expect(!result.cancelled)
        #expect(result.completed == ["a/b/.hidden", "empty", "other"])
        #expect(result.bytesCopied == 6)
        let last = log.withLock { $0.last }
        #expect(last?.phase == .executing)
        #expect(last?.completed == 3 && last?.total == 3)
        #expect(last?.bytesCompleted == 6 && last?.bytesTotal == 6)
        #expect(try f.names(f.right.appendingPathComponent("a/b")) == [".hidden"])
        #expect(try f.text(f.right.appendingPathComponent("a/b/.hidden")) == "abc")
        #expect(try f.names(f.left.appendingPathComponent("empty")).isEmpty)
        #expect(try f.text(f.left.appendingPathComponent("other")) == "xyz")

        let stale = try await FolderSyncNode.execute(plan, selections: choices, confirmed: true, replaceExisting: true)
        #expect(stale.completed.isEmpty)
        #expect(stale.failures.count == 3)
        let refreshed = try await f.compare()
        #expect(refreshed.entries.filter { $0.difference != .identical }.map(\.id) == ["a/b/skip"])
        let repeated = try await FolderSyncNode.execute(refreshed, selections: choices, confirmed: true)
        #expect(repeated.completed.isEmpty)
        #expect(repeated.skipped.count == 3)
        #expect(try f.names(f.right.appendingPathComponent("a/b")) == [".hidden"])
    }

    @Test func contentNotTimestampsAndExplicitReplacement() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        for root in [f.left, f.right] {
            for name in ["first", "second", "equal"] {
                let url = root.appendingPathComponent(name)
                try f.put(root == f.left || name == "equal" ? "AAA" : "BBB", at: url)
                try fm.setAttributes([.modificationDate: time, .posixPermissions: 0o640], ofItemAtPath: url.path)
            }
        }
        let plan = try await f.compare()
        #expect(plan.entries.map(\.difference) == [.identical, .different, .different])
        let choices: [String: FolderSyncDirection] = ["first": .leftToRight, "second": .rightToLeft]
        let refused = try await FolderSyncNode.execute(plan, selections: choices, confirmed: true)
        #expect(refused.skipped.count == 2 && refused.completed.isEmpty)
        #expect(refused.skipped.allSatisfy { $0.reason == .replacementDenied && $0.writeState == .notWritten })
        #expect(refused.bytesCopied == 0)
        #expect(try f.text(f.right.appendingPathComponent("first")) == "BBB")
        #expect(try f.text(f.left.appendingPathComponent("second")) == "AAA")

        let done = try await FolderSyncNode.execute(plan, selections: choices, confirmed: true, replaceExisting: true)
        #expect(done.failures.isEmpty)
        #expect(done.completed == ["first", "second"])
        #expect(done.bytesCopied == 6)
        #expect(try f.text(f.right.appendingPathComponent("first")) == "AAA")
        #expect(try f.text(f.left.appendingPathComponent("second")) == "BBB")
        for root in [f.left, f.right] {
            #expect(try f.names(root) == ["equal", "first", "second"])
            let attrs = try fm.attributesOfItem(atPath: root.appendingPathComponent("first").path)
            #expect(attrs[.modificationDate] as? Date == time)
            #expect(attrs[.posixPermissions] as? Int == 0o640)
        }
    }

    @Test func sameNameTypeMismatchAndLinksBlockDescent() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let dir = f.left.appendingPathComponent("dir")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try f.put("never", at: dir.appendingPathComponent("child"))
        try f.put("file", at: f.right.appendingPathComponent("dir"))
        try f.put("original", at: f.outside.appendingPathComponent("data"))
        try fm.createSymbolicLink(at: f.right.appendingPathComponent("link"), withDestinationURL: f.outside)
        try fm.createSymbolicLink(at: f.left.appendingPathComponent("broken"),
                                  withDestinationURL: f.outside.appendingPathComponent("missing"))
        try f.put("keep", at: f.left.appendingPathComponent("link"))
        #expect(mkfifo(f.left.appendingPathComponent("pipe").path, 0o600) == 0)
        let plan = try await f.compare()
        #expect(plan.entries.map(\.id) == ["broken", "dir", "link", "pipe"])
        #expect(plan.entries.map(\.difference) == [.unsupported, .typeConflict, .unsupported, .unsupported])
        #expect(!plan.entries.contains { $0.canSync(.rightToLeft) || $0.canSync(.leftToRight) })
        let choices = Dictionary(uniqueKeysWithValues: plan.entries.map { ($0.id, FolderSyncDirection.leftToRight) })
        let done = try await FolderSyncNode.execute(plan, selections: choices, confirmed: true, replaceExisting: true)
        #expect(done.skipped.count == 4 && done.completed.isEmpty)
        #expect(try f.text(f.right.appendingPathComponent("dir")) == "file")
        #expect(try f.names(f.outside) == ["data"])
        #expect(try f.text(f.outside.appendingPathComponent("data")) == "original")
    }
}

extension FolderSyncEngineTests {
    @Test func confirmationAndSelectionGuardBeforeAnyWrites() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.put("safe", at: f.left.appendingPathComponent("data"))
        let plan = try await f.compare()
        let valid: [String: FolderSyncDirection] = ["data": .leftToRight]
        await #expect(throws: FolderSyncError.self) {
            try await FolderSyncNode.execute(plan, selections: valid, confirmed: false, replaceExisting: true)
        }
        for invalid in ["../outside/value", "a/../../outside/name", f.outside.path, "", "data\0"] {
            var choices = valid
            choices[invalid] = .leftToRight
            await #expect(throws: FolderSyncError.self) {
                try await FolderSyncNode.execute(plan, selections: choices, confirmed: true)
            }
        }
        let rejected = try await FolderSyncNode.execute(plan, selections: ["data": .rightToLeft], confirmed: true)
        #expect(rejected.skipped.map(\.path) == ["data"])
        #expect(rejected.skipped.first?.reason == .invalidDirection)
        let empty = try await FolderSyncNode.execute(plan, selections: [:], confirmed: true)
        #expect(empty.completed.isEmpty && empty.skipped.isEmpty && empty.failures.isEmpty)
        #expect(try f.names(f.right).isEmpty)
        #expect(try f.names(f.outside).isEmpty)
    }

    @Test func rejectSameNestedLinkedOrReplacedRoots() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let alias = f.base.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: f.outside)
        let child = f.outside.appendingPathComponent("child")
        try fm.createDirectory(at: child, withIntermediateDirectories: false)
        for (a, b) in [(f.left, f.left), (f.base, f.right), (f.left, f.base), (f.left, alias),
                       (alias.appendingPathComponent("child"), f.right), (f.left, f.right.appendingPathComponent("missing"))] {
            await #expect(throws: FolderSyncError.self) {
                try await FolderSyncNode.compare(left: a, right: b)
            }
        }
        try f.put("data", at: f.left.appendingPathComponent("file"))
        let plan = try await f.compare()
        let movedRoot = f.base.appendingPathComponent("moved")
        try fm.moveItem(at: f.right, to: movedRoot)
        try fm.createDirectory(at: f.right, withIntermediateDirectories: false)
        await #expect(throws: FolderSyncError.self) {
            try await FolderSyncNode.execute(plan, selections: ["file": .leftToRight], confirmed: true)
        }
        #expect(try f.names(f.right).isEmpty)
        #expect(try f.names(movedRoot).isEmpty)
    }

    @Test func changedRowsFailIndependentlyAndNeverBecomeReplacements() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for name in ["a", "b", "c", "d", "e", "f"] {
            try f.put("source", at: f.left.appendingPathComponent(name))
        }
        try f.put("before", at: f.right.appendingPathComponent("b"))
        try f.put("before", at: f.right.appendingPathComponent("d"))
        let plan = try await f.compare()
        let choices = Dictionary(uniqueKeysWithValues: plan.entries.map { ($0.id, FolderSyncDirection.leftToRight) })
        try f.put("edited", at: f.left.appendingPathComponent("a"))
        try f.put("edited", at: f.right.appendingPathComponent("b"))
        try f.put("racer", at: f.right.appendingPathComponent("c"))
        try fm.removeItem(at: f.right.appendingPathComponent("d"))
        try fm.removeItem(at: f.left.appendingPathComponent("e"))
        try fm.createSymbolicLink(at: f.left.appendingPathComponent("e"), withDestinationURL: f.outside)
        let result = try await FolderSyncNode.execute(plan, selections: choices, confirmed: true, replaceExisting: true)
        #expect(result.completed == ["f"])
        #expect(result.failures.compactMap(\.path) == ["a", "b", "c", "d", "e"])
        #expect(result.failures.allSatisfy { $0.errorClass == .external })
        #expect(result.failures.allSatisfy { $0.reason == .changed && $0.writeState == .notWritten })
        #expect(try f.names(f.right) == ["b", "c", "f"])
        #expect(try f.text(f.right.appendingPathComponent("b")) == "edited")
        #expect(try f.text(f.right.appendingPathComponent("c")) == "racer")
        #expect(try f.text(f.right.appendingPathComponent("f")) == "source")
    }

    @Test(arguments: [true, false])
    func racingTargetCannotBeOverwritten(previouslyPresent: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let target = f.right.appendingPathComponent("changed")
        try Data(repeating: 7, count: 1_500_000).write(to: f.left.appendingPathComponent("changed"))
        if previouslyPresent { try f.put("before", at: target) }
        let plan = try await f.compare()
        let result = try await FolderSyncNode.execute(
            plan, selections: ["changed": .leftToRight], confirmed: true, replaceExisting: true
        ) { p in
            if p.bytesCompleted == 524_288 {
                do { try f.put("during", at: target) }
                catch { Issue.record(error) }
            }
        }
        #expect(result.completed.isEmpty)
        #expect(result.failures.map(\.path) == ["changed"])
        #expect(try f.text(target) == "during")
        #expect(try f.names(f.right) == ["changed"])
    }

    @Test func movedParentAndNewSymlinkDuringCopyDoNotRedirectCommit() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let parent = f.right.appendingPathComponent("dir")
        let moved = f.base.appendingPathComponent("moved")
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        try fm.createDirectory(at: f.left.appendingPathComponent("dir"), withIntermediateDirectories: false)
        try Data(repeating: 8, count: 1_000_000).write(to: f.left.appendingPathComponent("dir/item"))
        try f.put("protected", at: f.outside.appendingPathComponent("item"))
        let plan = try await f.compare()
        let result = try await FolderSyncNode.execute(plan, selections: ["dir/item": .leftToRight], confirmed: true) { p in
            if p.bytesCompleted == 524_288 {
                do {
                    try fm.moveItem(at: parent, to: moved)
                    try fm.createSymbolicLink(at: parent, withDestinationURL: f.outside)
                } catch { Issue.record(error) }
            }
        }
        #expect(result.completed.isEmpty && result.failures.count == 1)
        #expect(try f.text(f.outside.appendingPathComponent("item")) == "protected")
        #expect(try f.names(moved).isEmpty)
        #expect(try f.names(f.outside) == ["item"])
    }

    @Test func cancellationStopsScanAndDiscardsOnlyUncommittedCopy() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.put("one", at: f.left.appendingPathComponent("a"))
        try Data(repeating: 6, count: 1_200_000).write(to: f.left.appendingPathComponent("b"))
        try f.put("original", at: f.right.appendingPathComponent("b"))
        try f.put("later", at: f.left.appendingPathComponent("c"))
        let scan = Task {
            try await FolderSyncNode.compare(left: f.left, right: f.right) { p in
                if p.bytesCompleted > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await scan.value }
        #expect(try f.names(f.right) == ["b"])

        let plan = try await f.compare()
        let copy = Task {
            try await FolderSyncNode.execute(
                plan, selections: ["a": .leftToRight, "b": .leftToRight, "c": .leftToRight],
                confirmed: true, replaceExisting: true
            ) { p in
                if p.relativePath == "b" && p.bytesCompleted > 3 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let stopped = try await copy.value
        #expect(stopped.cancelled)
        #expect(stopped.completed == ["a"] && stopped.bytesCopied == 3)
        #expect(stopped.failures.isEmpty)
        #expect(try f.names(f.right) == ["a", "b"])
        #expect(try f.text(f.right.appendingPathComponent("a")) == "one")
        #expect(try f.text(f.right.appendingPathComponent("b")) == "original")
    }
}

extension FolderSyncEngineTests {
    @Test func emptyFilesAndNewDirectoryMetadata() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sourceDir = f.left.appendingPathComponent("folder")
        let targetDir = f.right.appendingPathComponent("folder")
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: false)
        let sourceFile = sourceDir.appendingPathComponent("empty")
        let targetFile = targetDir.appendingPathComponent("empty")
        try Data().write(to: sourceFile)
        try f.put("unselected", at: sourceDir.appendingPathComponent("extra"))
        let modified = Date(timeIntervalSince1970: 1_680_000_000)
        let attribute = "com.nspace.test"
        let value: [UInt8] = [1, 2, 3, 4]
        for url in [sourceDir, sourceFile] {
            let rc = value.withUnsafeBytes { setxattr(url.path, attribute, $0.baseAddress, $0.count, 0, 0) }
            #expect(rc == 0)
            try fm.setAttributes([.modificationDate: modified, .posixPermissions: url == sourceDir ? 0o750 : 0o640],
                                 ofItemAtPath: url.path)
        }
        let plan = try await f.compare()
        let result = try await FolderSyncNode.execute(
            plan, selections: ["folder": .leftToRight, "folder/empty": .leftToRight], confirmed: true
        )
        #expect(result.completed == ["folder", "folder/empty"])
        #expect(result.failures.isEmpty && result.bytesCopied == 0)
        #expect(try f.names(targetDir) == ["empty"])
        #expect(try Data(contentsOf: targetFile).isEmpty)
        for (source, copy) in [(sourceDir, targetDir), (sourceFile, targetFile)] {
            let original = try fm.attributesOfItem(atPath: source.path)
            let target = try fm.attributesOfItem(atPath: copy.path)
            #expect(target[.modificationDate] as? Date == modified)
            #expect(target[.posixPermissions] as? Int == original[.posixPermissions] as? Int)
            var buffer = [UInt8](repeating: 0, count: value.count)
            let size = buffer.withUnsafeMutableBytes { getxattr(copy.path, attribute, $0.baseAddress, $0.count, 0, 0) }
            #expect(size == value.count)
            #expect(buffer == value)
        }
    }

    @Test(arguments: [true, false])
    func changedSourceOrStagingNeverReplacesOriginal(changeSource: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = f.left.appendingPathComponent("source")
        let target = f.right.appendingPathComponent("source")
        try Data(repeating: 9, count: 1_100_000).write(to: source)
        try f.put("keep", at: target)
        let plan = try await f.compare()
        let result = try await FolderSyncNode.execute(
            plan, selections: ["source": .leftToRight], confirmed: true, replaceExisting: true
        ) { event in
            guard event.bytesCompleted == 524_288 else { return }
            do {
                let temporary = try #require(f.names(f.right).first { $0.hasPrefix(".nspace-sync-") })
                let url = changeSource ? source : f.right.appendingPathComponent(temporary)
                let writer = try FileHandle(forWritingTo: url)
                defer { try? writer.close() }
                try writer.write(contentsOf: Data([0]))
            } catch { Issue.record(error) }
        }
        #expect(result.failures.compactMap(\.path) == ["source"])
        #expect(result.completed.isEmpty)
        #expect(try f.text(target) == "keep")
        #expect(try f.names(f.right) == ["source"])
    }

    @Test func previouslyMissingParentCannotBeAdoptedFromOutsideThePlan() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let dir = f.left.appendingPathComponent("folder")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try f.put("file", at: dir.appendingPathComponent("data"))
        let plan = try await f.compare()
        try fm.createSymbolicLink(at: f.right.appendingPathComponent("folder"), withDestinationURL: f.outside)
        let result = try await FolderSyncNode.execute(
            plan, selections: ["folder": .leftToRight, "folder/data": .leftToRight], confirmed: true,
            replaceExisting: true
        )
        #expect(result.completed.isEmpty)
        #expect(result.failures.compactMap(\.path) == ["folder", "folder/data"])
        #expect(try f.names(f.outside).isEmpty)
    }

    @Test func independentConcurrentCreatesCanPublishOnlyOnce() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.put("race", at: f.left.appendingPathComponent("file"))
        let plan = try await f.compare()
        async let first = FolderSyncNode.execute(plan, selections: ["file": .leftToRight], confirmed: true)
        async let second = FolderSyncNode.execute(plan, selections: ["file": .leftToRight], confirmed: true)
        let results = try await [first, second]
        #expect(results.flatMap(\.completed) == ["file"])
        #expect(results.flatMap(\.failures).compactMap(\.path) == ["file"])
        #expect(try f.names(f.right) == ["file"])
        #expect(try f.text(f.right.appendingPathComponent("file")) == "race")
    }
}

extension FolderSyncEngineTests {
    @Test func namesWithCombiningCharactersAndCaseAliasesStaySeparate() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try fm.createDirectory(at: f.left.appendingPathComponent("子目录"), withIntermediateDirectories: false)
        let path = "子目录/\u{0301}report %2F"
        try f.put("valid", at: f.left.appendingPathComponent(path))
        try f.put("A", at: f.left.appendingPathComponent("A"))
        try f.put("a", at: f.right.appendingPathComponent("a"))
        let plan = try await f.compare()
        if fm.fileExists(atPath: f.right.appendingPathComponent("A").path) {
            let aliases = plan.entries.filter { $0.id == "A" || $0.id == "a" }
            #expect(aliases.count == 2 && aliases.allSatisfy { $0.difference == .unsupported })
            #expect(aliases.allSatisfy { $0.ambiguousName })
            let skipped = try await FolderSyncNode.execute(
                plan, selections: ["A": .leftToRight, "a": .rightToLeft], confirmed: true, replaceExisting: true)
            #expect(skipped.skipped.map(\.reason) == [.ambiguousName, .ambiguousName])
            #expect(skipped.completed.isEmpty && skipped.bytesCopied == 0)
        }
        let result = try await FolderSyncNode.execute(plan, selections: [path: .leftToRight], confirmed: true)
        #expect(result.completed == [path])
        #expect(result.failures.isEmpty)
        #expect(try f.text(f.right.appendingPathComponent(path)) == "valid")
        #expect(try f.text(f.right.appendingPathComponent("a")) == "a")
    }

    @Test func replacementDoesNotWriteThroughHardLinks() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let original = f.outside.appendingPathComponent("original")
        let destination = f.right.appendingPathComponent("file")
        try f.put("protected", at: original)
        try fm.linkItem(at: original, to: destination)
        try f.put("replacement", at: f.left.appendingPathComponent("file"))
        let plan = try await f.compare()
        let receipt = try await FolderSyncNode.execute(plan, selections: ["file": .leftToRight],
                                                       confirmed: true, replaceExisting: true)
        #expect(receipt.completed == ["file"] && receipt.failures.isEmpty)
        #expect(try f.text(original) == "protected")
        #expect(try f.text(destination) == "replacement")
    }

    @Test func typedValidationAndSystemErrorsKeepTheirDiagnostics() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let plan = try await f.compare()
        let missing = f.right.appendingPathComponent("missing")
        let absent = await #expect(throws: FolderSyncError.self) {
            try await FolderSyncNode.compare(left: f.left, right: missing)
        }
        #expect(absent?.reason == .system(ENOENT))
        #expect(absent?.path?.hasSuffix("/missing") == true)
        let overlap = await #expect(throws: FolderSyncError.self) {
            try await FolderSyncNode.compare(left: f.base, right: f.right)
        }
        #expect(overlap?.reason == .overlappingRoots)
        let invalidRoot = await #expect(throws: FolderSyncError.self) {
            try await FolderSyncNode.compare(left: URL(string: "invalid:folder")!, right: f.right)
        }
        #expect(invalidRoot?.reason == .nonLocalFolder)
        let unconfirmed = await #expect(throws: FolderSyncError.self) {
            try await FolderSyncNode.execute(plan, selections: [:], confirmed: false)
        }
        #expect(unconfirmed?.reason == .unconfirmed)
        let invalidSelection = await #expect(throws: FolderSyncError.self) {
            try await FolderSyncNode.execute(plan, selections: ["missing": .leftToRight], confirmed: true)
        }
        #expect(invalidSelection?.reason == .invalidSelection)
        let legacy = FolderSyncError(.logic, "legacy")
        #expect(legacy.reason == .unspecified && legacy.errorDescription == "legacy")
        for code in [EAGAIN, EACCES, EROFS, ENOSPC, ELOOP, EIO] {
            let original = FolderSyncError.system("name", code)
            let wrapped = original.at("dir/name")
            #expect(wrapped.reason == .system(code))
            #expect(wrapped.errorClass == original.errorClass)
            #expect(wrapped.localizedDescription == original.localizedDescription)
            #expect(wrapped.path == "dir/name" && wrapped.writeState == .notWritten)
        }
        #expect(try f.names(f.right).isEmpty)
    }

    @Test func failedDirectoryMetadataKeepsWriteState() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let dir = f.left.appendingPathComponent("folder")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let plan = try await f.compare()
        let receipt = try await FolderSyncNode.execute(plan, selections: ["folder": .leftToRight],
                                                       confirmed: true) { progress in
            if progress.completed == 1 {
                do { try f.put("changed", at: dir.appendingPathComponent("later")) }
                catch { Issue.record(error) }
            }
        }
        let issue = try #require(receipt.failures.first)
        #expect(issue.path == "folder" && issue.reason == .changed)
        #expect(issue.writeState == .directoryCreated)
        #expect(try f.names(f.right.appendingPathComponent("folder")).isEmpty)
    }

    /// 直接在一次真实交换后改变文件，确定地覆盖生产代码中极短的换名到校验窗口。
    enum AfterSwap: CaseIterable, Sendable { case changeTarget, changeOriginal, loseOriginal, denyCleanup, moveParent }

    @Test(arguments: AfterSwap.allCases)
    func replacementOutcomeAndRecoveryPath(_ scenario: AfterSwap) throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let parent = f.right.appendingPathComponent("nested")
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        let file = parent.appendingPathComponent("item")
        let backup = parent.appendingPathComponent(".nspace-sync-test")
        let moved = f.outside.appendingPathComponent("moved")
        try f.put("old", at: file)
        try f.put("new", at: backup)
        let handle = try Handle(open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC), path: parent.path)
        let target = try FileTree(f.right)
        target.records["nested"] = try handle.record("nested")
        let previous = try f.capture(file, in: handle)
        let ready = try f.capture(backup, in: handle)
        try #require(renameatx_np(handle.fd, backup.lastPathComponent, handle.fd, file.lastPathComponent,
                                  UInt32(RENAME_NOFOLLOW_ANY | RENAME_SWAP)) == 0)
        defer { _ = fchmod(handle.fd, 0o700) }
        switch scenario {
        case .changeTarget: try f.put("edited by another writer", at: file)
        case .changeOriginal: try f.put("old, edited", at: backup)
        case .loseOriginal:
            try f.put("different", at: file)
            try fm.moveItem(at: backup, to: f.outside.appendingPathComponent("moved"))
            try f.put("not the original", at: backup)
        case .denyCleanup:
            try #require(fchmod(handle.fd, 0o500) == 0)
        case .moveParent:
            try fm.moveItem(at: parent, to: moved)
            try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            try f.put("unrelated", at: file)
        }
        do {
            try handle.finishReplacement(file.lastPathComponent, temporary: backup.lastPathComponent,
                                         previous: previous, ready: ready, target: target,
                                         parent: "nested")
            Issue.record("Expected replacement warning")
        } catch let raw as FolderSyncError {
            let error = raw.at("nested/item")
            #expect(error.path == "nested/item" && error.localizedDescription == raw.localizedDescription)
            // F_GETPATH 提供物理卷路径；URL 可能仍以 /var 等系统别名表示同一个文件。
            let retained = scenario == .moveParent ? moved.appendingPathComponent(backup.lastPathComponent) : backup
            let physical = try #require(realpath(retained.path, nil))
            defer { free(physical) }
            let location = String(cString: physical)
            switch scenario {
            case .changeTarget:
                #expect(error.reason == .targetChanged(original: location))
                #expect(error.writeState == .replacementUnverified)
                #expect(try f.text(file) == "edited by another writer")
                #expect(try f.text(backup) == "old")
            case .changeOriginal:
                // 不能按暂存名盲目换回，保留改动过的原件，并明确指出恢复地址。
                #expect(error.reason == .targetChanged(original: location))
                #expect(error.writeState == .replacementUnverified)
                #expect(try f.text(file) == "new")
                #expect(try f.text(backup) == "old, edited")
            case .loseOriginal:
                #expect(error.reason == .replacementUnverified(candidate: location))
                #expect(error.writeState == .replacementUnverified)
                #expect(try f.text(backup) == "not the original")
            case .denyCleanup:
                #expect(error.reason == .originalRetained(original: location))
                #expect(error.writeState == .replaced)
                #expect(try f.text(file) == "new")
                #expect(try f.text(backup) == "old")
            case .moveParent:
                #expect(error.reason == .targetChanged(original: location))
                #expect(error.writeState == .replacementUnverified)
                #expect(try f.text(file) == "unrelated")
                #expect(try f.text(moved.appendingPathComponent("item")) == "new")
                #expect(try f.text(retained) == "old")
            }
        }
    }
}
