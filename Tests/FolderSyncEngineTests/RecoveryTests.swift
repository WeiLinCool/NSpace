import Darwin
@testable import FolderSyncEngine
import Foundation
import Testing

private let attribute = "com.nspace.sync-recovery"

private func tag(_ url: URL, _ byte: UInt8) throws {
    var value = byte
    try #require(setxattr(url.path, attribute, &value, 1, 0, 0) == 0)
}

private func readTag(_ url: URL) throws -> UInt8 {
    var value: UInt8 = 0
    try #require(getxattr(url.path, attribute, &value, 1, 0, 0) == 1)
    return value
}

private func info(_ url: URL) throws -> stat {
    var value = stat()
    try #require(lstat(url.path, &value) == 0)
    return value
}

extension FolderSyncEngineTests {
    enum DirectoryEdit: CaseIterable, Sendable { case permissions, attribute, both }

    @Test(arguments: DirectoryEdit.allCases)
    func protectDirectoryEditedWhileCopying(_ edit: DirectoryEdit) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = f.left.appendingPathComponent("d")
        let target = f.right.appendingPathComponent("d")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try #require(chmod(source.path, 0o755) == 0)
        try tag(source, 1)
        let data = Data(repeating: 42, count: 700_000)
        try data.write(to: source.appendingPathComponent("f"))
        try f.put("later", at: source.appendingPathComponent("g"))
        let plan = try await f.compare()
        let result = try await FolderSyncNode.execute(
            plan, selections: ["d/f": .leftToRight, "d/g": .leftToRight], confirmed: true
        ) { event in
            guard event.bytesCompleted == Handle.chunkSize else { return }
            do {
                if edit != .attribute { try #require(chmod(target.path, 0o750) == 0) }
                if edit != .permissions { try tag(target, 2) }
            } catch { Issue.record(error) }
        }
        #expect(result.completed == ["d/f", "d/g"])
        #expect(result.failures.map(\.path) == ["d"])
        #expect(result.failures.first?.writeState == .directoryCreated)
        #expect(result.failures.first?.directoryMetadataFailed == true)
        #expect(result.failures.first?.reason == .changed)
        if edit != .attribute { #expect(try info(target).st_mode & 0o777 == 0o750) }
        if edit != .permissions { #expect(try readTag(target) == 2) }
        #expect(try readTag(source) == 1)
        #expect(try Data(contentsOf: target.appendingPathComponent("f")) == data)
        #expect(try f.text(target.appendingPathComponent("g")) == "later")
    }

    @Test func metadataFailureIsNotAlsoSuccessful() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = f.left.appendingPathComponent("d")
        let target = f.right.appendingPathComponent("d")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try f.put("ok", at: source.appendingPathComponent("f"))
        let plan = try await f.compare()
        let result = try await FolderSyncNode.execute(plan, selections: ["d": .leftToRight, "d/f": .leftToRight],
                                                       confirmed: true) { event in
            if event.completed == 2 {
                do { try f.put("late", at: source.appendingPathComponent("new")) }
                catch { Issue.record(error) }
            }
        }
        #expect(result.completed == ["d/f"])
        #expect(result.failures.map(\.path) == ["d"])
        #expect(result.failures.first?.writeState == .directoryCreated)
        #expect(result.failures.first?.directoryMetadataFailed == true)
        #expect(result.bytesCopied == 2)
        #expect(try f.names(target) == ["f"])
        #expect(try f.text(target.appendingPathComponent("f")) == "ok")
    }

    @Test(arguments: [true, false])
    func cancellationInsideReadOnlyTreeAllowsRetry(explicit: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = f.left.appendingPathComponent("d")
        let target = f.right.appendingPathComponent("d")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let bytes = Data(repeating: 17, count: 700_000)
        try bytes.write(to: source.appendingPathComponent("f"))
        try #require(chmod(source.path, 0o555) == 0)
        defer {
            _ = chmod(source.path, 0o700)
            _ = chmod(target.path, 0o700)
        }
        let plan = try await f.compare()
        let choices: [String: FolderSyncDirection] = ["d": explicit ? .leftToRight : .skip, "d/f": .leftToRight]
        let result = try await Task {
            try await FolderSyncNode.execute(plan, selections: choices, confirmed: true) { event in
                if event.bytesCompleted > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }.value
        #expect(result.cancelled && result.bytesCopied == 0)
        #expect(result.completed.isEmpty && result.failures.isEmpty)
        #expect(result.unfinishedDirectories.map(\.path) == ["d"])
        #expect(result.unfinishedDirectories.first?.side == .right)
        #expect(result.selectedCount == (explicit ? 2 : 1))
        if FileManager.default.fileExists(atPath: target.path) {
            #expect(try f.names(target).isEmpty)
            #expect(try info(target).st_mode & 0o300 == 0o300)
        }
        let retry = try await FolderSyncNode.execute(f.compare(), selections: ["d/f": .leftToRight], confirmed: true)
        #expect(retry.completed == ["d/f"] && retry.failures.isEmpty)
        #expect(try Data(contentsOf: target.appendingPathComponent("f")) == bytes)
    }

    @Test func cancellingInAnotherBranchDoesNotSkipCompletedDirectoryAttributes() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = f.left.appendingPathComponent("a")
        let target = f.right.appendingPathComponent("a")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try tag(source, 9)
        try #require(chmod(source.path, 0o750) == 0)
        try f.put("first", at: source.appendingPathComponent("f"))
        try f.put("next", at: f.left.appendingPathComponent("z"))
        let plan = try await f.compare()
        let result = try await Task {
            try await FolderSyncNode.execute(
                plan, selections: ["a": .leftToRight, "a/f": .leftToRight, "z": .leftToRight], confirmed: true
            ) { event in
                if event.relativePath == "z" { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }.value
        #expect(result.cancelled && result.failures.isEmpty)
        #expect(result.completed == ["a", "a/f"])
        #expect(try info(target).st_mode & 0o777 == 0o750)
        #expect(try readTag(target) == 9)
        #expect(try f.names(f.right) == ["a"])
    }

    enum AliasEdit: CaseIterable, Sendable { case none, content, attribute, linkCount }

    @Test(arguments: AliasEdit.allCases)
    func mixedDirectionsWithHardLinks(_ edit: AliasEdit) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let a = f.right.appendingPathComponent("a")
        let b = f.right.appendingPathComponent("b")
        let leftB = f.left.appendingPathComponent("b")
        try f.put("A", at: f.left.appendingPathComponent("a"))
        try f.put("B", at: leftB)
        try f.put("old", at: a)
        try tag(a, 1)
        try FileManager.default.linkItem(at: a, to: b)
        let plan = try await f.compare()
        let result = try await FolderSyncNode.execute(plan, selections: ["a": .leftToRight, "b": .rightToLeft],
                                                       confirmed: true, replaceExisting: true) { event in
            guard event.relativePath == "a", event.completed == 1 else { return }
            do {
                switch edit {
                case .none: break
                case .content: try f.put("mod", at: b)
                case .attribute: try tag(b, 2)
                case .linkCount:
                    try FileManager.default.linkItem(at: b, to: f.outside.appendingPathComponent("extra"))
                }
            } catch { Issue.record(error) }
        }
        #expect(try f.text(a) == "A")
        #expect(try f.text(b) == (edit == .content ? "mod" : "old"))
        #expect(try readTag(b) == (edit == .attribute ? 2 : 1))
        if edit == .none {
            #expect(result.completed == ["a", "b"] && result.failures.isEmpty)
            #expect(result.bytesCopied == 4)
            #expect(try f.text(leftB) == "old")
            #expect(try readTag(leftB) == 1)
        } else {
            #expect(result.completed == ["a"])
            #expect(result.failures.map(\.reason) == [.changed])
            #expect(try f.text(leftB) == "B")
        }
    }

    @Test func repeatedHardLinkRemovalAcrossBothRootsKeepsTheRemainingCopy() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let original = f.outside.appendingPathComponent("original")
        try f.put("source", at: original)
        try tag(original, 8)
        for alias in [f.right.appendingPathComponent("a"), f.left.appendingPathComponent("b"),
                      f.right.appendingPathComponent("c")] {
            try FileManager.default.linkItem(at: original, to: alias)
        }
        try f.put("first", at: f.left.appendingPathComponent("a"))
        try f.put("second", at: f.right.appendingPathComponent("b"))
        try f.put("third", at: f.left.appendingPathComponent("c"))
        let plan = try await f.compare()
        let result = try await FolderSyncNode.execute(
            plan, selections: ["a": .leftToRight, "b": .rightToLeft, "c": .rightToLeft],
            confirmed: true, replaceExisting: true
        )
        #expect(result.completed == ["a", "b", "c"] && result.failures.isEmpty)
        for root in [f.left, f.right] {
            #expect(try f.text(root.appendingPathComponent("a")) == "first")
            #expect(try f.text(root.appendingPathComponent("b")) == "second")
            #expect(try f.text(root.appendingPathComponent("c")) == "source")
            #expect(try readTag(root.appendingPathComponent("c")) == 8)
        }
        #expect(try info(original).st_nlink == 2)
        #expect(try f.text(original) == "source")
        #expect(try readTag(original) == 8)
    }

    enum ExchangeEdit: CaseIterable, Sendable { case otherObject, oldBytes, newBytes }

    @Test(arguments: ExchangeEdit.allCases)
    func exchangeNeverPublishesAStrangerOrDeletesAnEdit(_ edit: ExchangeEdit) throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let dest = f.right.appendingPathComponent("file")
        let temp = f.right.appendingPathComponent(".nspace-sync-test")
        let saved = f.outside.appendingPathComponent("saved")
        try f.put("OLD", at: dest)
        try tag(dest, 17)
        try f.put("NEW", at: temp)
        let target = try FileTree(f.right)
        let h = try Handle(open(f.right.path, O_RDONLY | O_DIRECTORY), path: f.right.path)
        let previous = try f.capture(dest, in: h), ready = try f.capture(temp, in: h)
        try #require(renameatx_np(h.fd, temp.lastPathComponent, h.fd, "file",
                                  UInt32(RENAME_NOFOLLOW_ANY | RENAME_SWAP)) == 0)
        switch edit {
        case .otherObject:
            try FileManager.default.moveItem(at: temp, to: saved)
            try f.put("???", at: temp)
        case .oldBytes, .newBytes:
            let url = edit == .oldBytes ? temp : dest
            let before = try info(url)
            try f.put("MOD", at: url)
            try #require(utimensat(AT_FDCWD, url.path, [before.st_atimespec, before.st_mtimespec], 0) == 0)
        }
        let error = #expect(throws: FolderSyncError.self) {
            try h.finishReplacement("file", temporary: temp.lastPathComponent, previous: previous, ready: ready,
                                    target: target, parent: "")
        }
        #expect(error?.writeState == .replacementUnverified)
        #expect(try f.text(dest) == (edit == .newBytes ? "MOD" : "NEW"))
        if edit == .otherObject {
            guard case .replacementUnverified = error?.reason else { Issue.record("Missing warning"); return }
            #expect(try f.text(saved) == "OLD")
            #expect(try f.text(temp) == "???")
        } else {
            guard case .targetChanged(let path) = error?.reason else { Issue.record("Missing original"); return }
            #expect(try info(URL(fileURLWithPath: path)).st_ino == previous.info.st_ino)
            #expect(try f.text(temp) == (edit == .oldBytes ? "MOD" : "OLD"))
            #expect(try readTag(temp) == 17)
        }
    }
}
