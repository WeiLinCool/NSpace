import ArchiveEngine
import Darwin
import Foundation
import NSpaceContracts
import Testing
import zlib

/// 只走公开入口，输出和出错后的磁盘状态分别核验。
@Suite struct ArchiveIntegrityTests {
    private typealias Fixture = ArchiveBrowsingTests.Fixture
    private let engine = ArchiveEngineNode()

    private func whole(_ archive: URL, to directory: URL, password: String? = nil,
                       wrap: Bool = true) async throws -> [URL] {
        let options = ArchiveOptions(password: password, extractInto: directory, createWrapper: wrap)
        let spec = OperationSpec(kind: .extract, sources: [archive], archiveOptions: options)
        return try await engine.execute(spec, context: ArchiveEngineTests.ctx()).createdURLs
    }

    @Test func literalArchiveWithPeerPasswordAndRetry() async throws {
        let f = try Fixture()
        try f.write("wanted", Data("right".utf8))
        try f.write("peer", Data("wrong".utf8))
        try f.run("zip", ["-q", "-P", "fixture", "[1].zip", "wanted"])
        try f.run("zip", ["-q", "-P", "fixture", "1.zip", "peer"])
        let archive = f.url("[1].zip")
        let original = try Data(contentsOf: archive)
        await #expect(throws: ArchiveError.self) { try await whole(archive, to: f.out, password: "wrong") }
        #expect(try f.contents(f.out).isEmpty)
        for name in ["wanted", "wanted 2"] {
            let results = try await whole(archive, to: f.out, password: "fixture")
            #expect(results.map(\.lastPathComponent) == [name])
            #expect(try Data(contentsOf: #require(results.first)) == Data("right".utf8))
        }
        #expect(try f.contents(f.out) == ["wanted", "wanted 2"])
        #expect(try Data(contentsOf: archive) == original)
    }

    @Test(arguments: ["zip", "tar.gz"])
    func caseCollisionInNestedFolderFailsWithoutPublishing(ext: String) async throws {
        let f = try Fixture()
        try f.write("folder/A.txt", Data("one".utf8))
        try f.write("folder/B.txt", Data("two".utf8))
        try f.write("output/keep")
        let archive = f.url("case." + ext)
        if ext == "zip" {
            try f.run("zip", ["-q", "case.zip", "folder/A.txt", "folder/B.txt"])
            var data = try Data(contentsOf: archive)
            while let range = data.range(of: Data("B.txt".utf8)) {
                data.replaceSubrange(range, with: "a.txt".utf8)
            }
            try data.write(to: archive)
        } else {
            try f.run("tar", ["-czf", "case.tar.gz", "-s", "|B.txt|a.txt|", "folder/A.txt", "folder/B.txt"])
        }
        let original = try Data(contentsOf: archive)
        if FileManager.default.fileExists(atPath: f.url("folder/a.txt").path) {
            await #expect(throws: ArchiveError.self) { try await whole(archive, to: f.out) }
            #expect(try f.contents(f.out) == ["keep"])
        } else {
            _ = try await whole(archive, to: f.out)
            #expect(try Data(contentsOf: f.url("output/folder/A.txt")) == Data("one".utf8))
            #expect(try Data(contentsOf: f.url("output/folder/a.txt")) == Data("two".utf8))
        }
        #expect(try Data(contentsOf: f.url("output/keep")) == Data("hello".utf8))
        #expect(try Data(contentsOf: archive) == original)
    }

    @Test(arguments: [true, false])
    func ordinaryDotUnderscoreFileIsPublished(wrap: Bool) async throws {
        let f = try Fixture()
        try f.write("._note", Data("plain bytes".utf8))
        try f.write("note")
        try f.run("zip", ["-q", "pair.zip", "._note", "note"])
        let results = try await whole(f.url("pair.zip"), to: f.out, wrap: wrap)
        #expect(results.map(\.lastPathComponent).sorted() == (wrap ? ["pair"] : ["._note", "note"]))
        let root = wrap ? f.url("output/pair") : f.out
        #expect(try Data(contentsOf: root.appendingPathComponent("._note")) == Data("plain bytes".utf8))
        #expect(try Data(contentsOf: root.appendingPathComponent("note")) == Data("hello".utf8))
        try ArchiveEngineTests.assertNoStaging(in: f.out)
    }

    @Test func distinctDirectorySpellingsDoNotMerge() async throws {
        let f = try Fixture()
        try f.write("Dir/first")
        try f.write("Sub/second")
        try f.run("zip", ["-q", "-D", "dirs.zip", "Dir/first", "Sub/second"])
        let archive = f.url("dirs.zip")
        var data = try Data(contentsOf: archive)
        while let range = data.range(of: Data("Sub/".utf8)) {
            data.replaceSubrange(range, with: "dir/".utf8)
        }
        try data.write(to: archive)
        if FileManager.default.fileExists(atPath: f.url("dir").path) {
            await #expect(throws: ArchiveError.self) { try await whole(archive, to: f.out) }
            #expect(try f.contents(f.out).isEmpty)
        } else {
            _ = try await whole(archive, to: f.out)
            #expect(try f.contents(f.url("output/dirs")) == ["Dir", "dir"])
        }
        #expect(try Data(contentsOf: archive) == data)
    }

    @Test func tarRoundTripPreservesExtendedAttributes() async throws {
        let f = try Fixture()
        try f.write("data")
        let source = f.url("data")
        let attribute = "com.nspace.test.fixture"
        let tag = Data("meta".utf8)
        try #require(tag.withUnsafeBytes { setxattr(source.path, attribute, $0.baseAddress, tag.count, 0, 0) } == 0)
        let spec = OperationSpec(kind: .compress, sources: [source], archiveOptions: ArchiveOptions(format: "tar.gz"))
        let result = try await engine.execute(spec, context: ArchiveEngineTests.ctx())
        let archive = try #require(result.createdURLs.first)
        let tree = try await engine.browse(archive)
        #expect(tree.entries.map(\.path) == ["data"])
        // 5 字节正文和 4 字节属性。两套 PAX 表示只能计一次，超限时不能发布。
        await #expect(throws: ArchiveError.self) {
            try await engine.extractSelected(["data"], from: tree, to: f.out, maxBytes: 8)
        }
        #expect(try f.contents(f.out).isEmpty)
        let selected = try await engine.extractSelected(["data"], from: tree, to: f.out, maxBytes: 9)
        let copy = selected.appendingPathComponent("data")
        var selectedTag = Data(count: tag.count)
        let count = selectedTag.withUnsafeMutableBytes { getxattr(copy.path, attribute, $0.baseAddress, tag.count, 0, 0) }
        #expect(count == tag.count && selectedTag == tag)
        let paths = try await whole(archive, to: f.out)
        let output = try #require(paths.first)
        #expect(try Data(contentsOf: output) == Data("hello".utf8))
        var value = Data(count: tag.count)
        let n = value.withUnsafeMutableBytes { getxattr(output.path, attribute, $0.baseAddress, tag.count, 0, 0) }
        #expect(n == tag.count && value == tag)
    }

    @Test func literalDotUnderscoreInTarIsNotMetadata() async throws {
        let f = try Fixture()
        let content = Data(repeating: 85, count: 64)
        try f.write("._note", content)
        try f.write("note")
        try f.run("tar", ["-czf", "pair.tgz", "._note", "note"])
        let archive = f.url("pair.tgz")
        let listing = try await engine.browse(archive)
        #expect(listing.entries.map(\.path) == ["._note", "note"])
        let selected = try await engine.extractSelected(["._note"], from: listing, to: f.out)
        #expect(try Data(contentsOf: selected.appendingPathComponent("._note")) == content)
        let results = try await whole(archive, to: f.out)
        let folder = try #require(results.first)
        #expect(try Data(contentsOf: folder.appendingPathComponent("._note")) == content)
        #expect(try Data(contentsOf: folder.appendingPathComponent("note")) == Data("hello".utf8))
        try ArchiveEngineTests.assertNoStaging(in: f.out)
    }

    @Test(arguments: ["single", "pair", "nested"])
    func createTarPreservesLiteralSidecars(layout: String) async throws {
        let f = try Fixture()
        let prefix = layout == "nested" ? "tree/sub/" : ""
        let names = (layout == "single" ? ["._note"] : ["._note", "note"]).map { prefix + $0 }
        let attribute = "com.nspace.test.literal"
        for name in names {
            let file = f.url(name)
            let tag = Data([77, 0, 65]) + Data(name.utf8)
            try f.write(name, Data((name + " raw bytes").utf8) + Data(repeating: 81, count: 200))
            try #require(tag.withUnsafeBytes { setxattr(file.path, attribute, $0.baseAddress, tag.count, 0, 0) } == 0)
        }
        let sources = layout == "nested" ? [f.url("tree")] : names.map(f.url)
        let spec = OperationSpec(kind: .compress, sources: sources, destination: f.out,
                                 newName: "saved", archiveOptions: ArchiveOptions(format: "tar.gz"))
        let receipt = try await engine.execute(spec, context: ArchiveEngineTests.ctx())
        let archive = try #require(receipt.createdURLs.first)
        // 先独立读取原始成员，禁止系统工具把 ._note 合并为 note 的元数据。
        for name in names {
            try f.run("tar", ["-xOzf", archive.path, "--options", "tar:!mac-ext", "./" + name], stdout: "raw")
            #expect(try Data(contentsOf: f.url("raw")) == Data(contentsOf: f.url(name)))
        }
        let listing = try await engine.browse(archive)
        #expect(listing.entries.filter { !$0.isDirectory }.map(\.path).sorted() == names.sorted())
        let selected = try await engine.extractSelected(names, from: listing, to: f.out)
        _ = try await whole(archive, to: f.out, wrap: false)
        for name in names {
            let expected = Data((name + " raw bytes").utf8) + Data(repeating: 81, count: 200)
            let wholeFile = f.out.appendingPathComponent(name)
            for url in [f.url(name), selected.appendingPathComponent(name), wholeFile] {
                #expect(try Data(contentsOf: url) == expected)
            }
            let tag = Data([77, 0, 65]) + Data(name.utf8)
            for file in [wholeFile, selected.appendingPathComponent(name)] {
                var value = Data(count: tag.count)
                let n = value.withUnsafeMutableBytes { getxattr(file.path, attribute, $0.baseAddress, tag.count, 0, 0) }
                #expect(n == tag.count && value == tag)
            }
        }
        try ArchiveEngineTests.assertNoStaging(in: f.out)
    }

    @Test func ambiguousAppleDoubleInputFailsBeforePublication() async throws {
        let f = try Fixture()
        // 有效 AppleDouble 开头。浏览器会将其识别为元数据，不能承诺按原文件回读。
        var blob = Data([0, 5, 22, 7, 0, 2, 0, 0]) + Data(repeating: 0, count: 30)
        blob[25] = 1
        blob[29] = 2
        blob[33] = 38
        try f.write("nested/._note", blob)
        try f.write("nested/note")
        try f.write("output/saved.tar.gz")
        let spec = OperationSpec(kind: .compress, sources: [f.url("nested")], destination: f.out,
                                 newName: "saved", archiveOptions: ArchiveOptions(format: "tar.gz"))
        await #expect(throws: ArchiveError.self) { try await engine.execute(spec, context: ArchiveEngineTests.ctx()) }
        #expect(try f.contents(f.out) == ["saved.tar.gz"])
        #expect(try Data(contentsOf: f.url("output/saved.tar.gz")) == Data("hello".utf8))
        #expect(try Data(contentsOf: f.url("nested/._note")) == blob)
        #expect(try Data(contentsOf: f.url("nested/note")) == Data("hello".utf8))
    }

    @Test func wholeRejectsDirectoryAndSymlinkBeforeStartingBatch() async throws {
        let f = try Fixture()
        try f.write("folder.zip/keep")
        try f.write("note")
        try f.write("output/keep")
        try f.run("zip", ["-q", "valid.zip", "note"])
        let target = f.url("valid.zip"), alias = f.url("alias.zip")
        let original = try Data(contentsOf: target)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        for bad in [alias, f.url("folder.zip")] {
            await #expect(throws: ArchiveError.self) { try await whole(bad, to: f.out) }
            let batch = OperationSpec(kind: .extract, sources: [target, bad],
                                      archiveOptions: ArchiveOptions(extractInto: f.out))
            await #expect(throws: ArchiveError.self) { try await engine.execute(batch, context: ArchiveEngineTests.ctx()) }
            #expect(try f.contents(f.out) == ["keep"])
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path) == target.path)
        #expect(try Data(contentsOf: target) == original)
        #expect(try Data(contentsOf: f.url("folder.zip/keep")) == Data("hello".utf8))
        #expect(try Data(contentsOf: f.url("output/keep")) == Data("hello".utf8))
    }

    @Test(arguments: ["encrypted", "broken"])
    func laterArchiveFailureLeavesNoPublishedResults(reason: String) async throws {
        let f = try Fixture()
        try f.write("first")
        try f.write("second")
        try f.write("output/first", Data("existing".utf8))
        try f.run("zip", ["-q", "ok.zip", "first"])
        if reason == "encrypted" {
            try f.run("zip", ["-q", "-P", "fixture", "late.zip", "second"])
        } else {
            try f.write("late.zip", Data("broken".utf8))
        }
        let sources = [f.url("ok.zip"), f.url("late.zip")]
        let before = try sources.map { try Data(contentsOf: $0) }
        let spec = OperationSpec(kind: .extract, sources: sources, archiveOptions: ArchiveOptions(extractInto: f.out))
        await #expect(throws: ArchiveError.self) { try await engine.execute(spec, context: ArchiveEngineTests.ctx()) }
        #expect(try f.contents(f.out) == ["first"])
        #expect(try Data(contentsOf: f.url("output/first")) == Data("existing".utf8))
        #expect(try sources.map { try Data(contentsOf: $0) } == before)
        if reason == "encrypted" {
            let retry = OperationSpec(kind: .extract, sources: sources,
                                      archiveOptions: ArchiveOptions(password: "fixture", extractInto: f.out))
            let receipt = try await engine.execute(retry, context: ArchiveEngineTests.ctx())
            #expect(receipt.filesDone == 2 && receipt.failures.isEmpty)
            #expect(receipt.createdURLs.map(\.lastPathComponent) == ["first 2", "second"])
            #expect(try f.contents(f.out) == ["first", "first 2", "second"])
        }
    }

    @Test func publicationFailureKeepsUserEditsAndReturnsPartialReceipt() async throws {
        let f = try Fixture()
        for name in ["first", "second"] {
            try f.write(name)
            try f.run("zip", ["-q", name + ".zip", name])
        }
        let first = f.url("first.zip"), second = f.url("second.zip")
        let result = f.url("output/first"), changed = Data("user changed".utf8)
        let context = NodeContext(operationID: UUID(), report: { event in
            guard case .progress(1, _, _) = event else { return }
            // 第一包刚发布时用户编辑产物、替换稍后要提交的第二包。
            try? changed.write(to: result, options: .atomic)
            try? changed.write(to: second, options: .atomic)
        }, resolveConflicts: { _ in nil })
        let spec = OperationSpec(kind: .extract, sources: [first, second], archiveOptions: ArchiveOptions(extractInto: f.out))
        let receipt = try await engine.execute(spec, context: context)
        #expect(receipt.filesDone == 1)
        #expect(receipt.createdURLs.map(\.path) == [result.path])
        #expect(receipt.failures.map(\.url) == [second])
        #expect(try f.contents(f.out) == ["first"])
        #expect(try Data(contentsOf: result) == changed)
        #expect(try Data(contentsOf: second) == changed)
    }

    @Test(arguments: ["tar", "tgz", "tbz2", "txz"])
    func wholeTarKeepsExecutableAndLinks(ext: String) async throws {
        let f = try Fixture()
        let file = f.url("tree/tool")
        try f.write("tree/tool")
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try fm.linkItem(at: file, to: f.url("tree/extra"))
        try fm.createSymbolicLink(atPath: f.url("tree/ref").path, withDestinationPath: "tool")
        let flag = try #require(["tar": "-cf", "tgz": "-czf", "tbz2": "-cjf", "txz": "-cJf"][ext])
        try f.run("tar", [flag, "bundle." + ext, "./tree"])
        let paths = try await whole(f.url("bundle." + ext), to: f.out)
        #expect(paths.map(\.lastPathComponent) == ["tree"])
        let output = f.url("output/tree/tool")
        let attributes = try fm.attributesOfItem(atPath: output.path)
        let alias = try fm.attributesOfItem(atPath: f.url("output/tree/extra").path)
        #expect(attributes[.systemFileNumber] as? UInt64 == alias[.systemFileNumber] as? UInt64)
        #expect(fm.isExecutableFile(atPath: output.path))
        #expect(try fm.destinationOfSymbolicLink(atPath: f.url("output/tree/ref").path) == "tool")
        #expect(try Data(contentsOf: output) == Data("hello".utf8))
        #expect(try f.contents(f.out) == ["tree"])
    }

    @Test(arguments: ["gz", "bz2", "Z"])
    func wholeSingleStreamsKeepOriginalAndNumberOutput(ext: String) async throws {
        let f = try Fixture()
        let data = Data(repeating: 99, count: 75_000)
        try f.write("item", data)
        try f.write("output/item")
        if ext == "Z" {
            try f.run("compress", ["-f", "item"])
        } else {
            try f.run(ext == "gz" ? "gzip" : "bzip2", ["-c", "item"], stdout: "item." + ext)
        }
        let archive = f.url("item." + ext)
        let before = try Data(contentsOf: archive)
        let result = try await whole(archive, to: f.out)
        #expect(result.map(\.lastPathComponent) == ["item 2"])
        #expect(try Data(contentsOf: f.url("output/item 2")) == data)
        #expect(try Data(contentsOf: f.url("output/item")) == Data("hello".utf8))
        #expect(try Data(contentsOf: archive) == before)
    }

    @Test(arguments: ["gz", "tar.gz"])
    func changedPayloadWithOriginalGzipChecksumIsNeverPublished(ext: String) async throws {
        let f = try Fixture()
        let content = Data("original bytes".utf8)
        try f.write("item", content)
        try f.run("tar", ["--format=ustar", "-cf", "raw.tar", "item"])
        let input = ext == "gz" ? content : try Data(contentsOf: f.url("raw.tar"))
        let archive = f.url("sample." + ext)
        let stream = try #require(gzopen(archive.path, "wb0"))
        let written = input.withUnsafeBytes { gzwrite(stream, $0.baseAddress, UInt32(input.count)) }
        #expect(gzclose(stream) == Z_OK)
        #expect(Int(written) == input.count)
        var data = try Data(contentsOf: archive)
        let offset = try #require(data.range(of: content)?.lowerBound)
        data[offset] ^= 1
        try data.write(to: archive)
        do {
            let listing = try await engine.browse(archive)
            await #expect(throws: ArchiveError.self) {
                try await engine.extractSelected(listing.entries.map(\.path), from: listing, to: f.out)
            }
        } catch is ArchiveError { /* 浏览阶段已拒绝损坏内容也可接受 */ }
        #expect(try f.contents(f.out).isEmpty)
        await #expect(throws: ArchiveError.self) { try await whole(archive, to: f.out) }
        #expect(try f.contents(f.out).isEmpty)
        #expect(try Data(contentsOf: archive) == data)
    }

    @Test(arguments: ["zip", "tar.gz"])
    func compressLiteralNamesAndRejectMixedParents(format: String) async throws {
        let f = try Fixture()
        for name in ["one", "-q", "@item", "[1]", "1", "other/one"] {
            try f.write(name, Data(name.utf8))
        }
        let options = ArchiveOptions(format: format)
        let mixed = OperationSpec(kind: .compress, sources: [f.url("one"), f.url("other/one")],
                                  destination: f.out, archiveOptions: options)
        await #expect(throws: ArchiveError.self) {
            try await engine.execute(mixed, context: ArchiveEngineTests.ctx())
        }
        #expect(try f.contents(f.out).isEmpty)
        let names = ["one", "-q", "@item", "[1]"]
        let spec = OperationSpec(kind: .compress, sources: names.map(f.url), destination: f.out,
                                 newName: "literal", archiveOptions: options)
        let result = try await engine.execute(spec, context: ArchiveEngineTests.ctx())
        let archive = try #require(result.createdURLs.first)
        let listing = try await engine.browse(archive)
        #expect(listing.children().map(\.name).sorted() == names.sorted())
        let dest = try await engine.extractSelected(names, from: listing, to: f.out)
        for name in names {
            #expect(try Data(contentsOf: dest.appendingPathComponent(name)) == Data(name.utf8))
            #expect(try Data(contentsOf: f.url(name)) == Data(name.utf8))
        }
        #expect(try Data(contentsOf: f.url("other/one")) == Data("other/one".utf8))
    }

    @Test(arguments: [4, 40, 65_531])
    func zipCommentCanContainEndSignature(padding: Int) async throws {
        let f = try Fixture()
        try f.write("item")
        try f.run("zip", ["-q", "note.zip", "item"])
        let archive = f.url("note.zip")
        var data = try Data(contentsOf: archive)
        let length = padding + 4
        data[data.count - 2] = UInt8(truncatingIfNeeded: length)
        data[data.count - 1] = UInt8(length >> 8)
        data.append(contentsOf: [80, 75, 5, 6])
        data.append(Data(repeating: 88, count: padding))
        try data.write(to: archive)
        let listing = try await engine.browse(archive)
        let dest = try await engine.extractSelected(["item"], from: listing, to: f.out)
        #expect(try Data(contentsOf: dest.appendingPathComponent("item")) == Data("hello".utf8))
        let results = try await whole(archive, to: f.out)
        #expect(try Data(contentsOf: #require(results.first)) == Data("hello".utf8))
        #expect(try Data(contentsOf: archive) == data)
    }

    @Test(arguments: [false, true])
    func movedDestinationIsNotReportedAtAnUnrelatedPath(wholeArchive: Bool) async throws {
        let f = try Fixture()
        var tar = Data()
        for index in 0..<1500 { tar.append(ArchiveBrowsingTests.header("dir/\(index)")) }
        tar.append(Data(repeating: 0, count: 1024))
        try f.write("move.tar", tar)
        let listing = try await engine.browse(f.url("move.tar"))
        let out = f.out
        let task = Task.detached {
            if wholeArchive {
                let result = try await whole(listing.archive, to: out)
                return try #require(result.first)
            }
            return try await engine.extractSelected(["dir"], from: listing, to: out)
        }
        defer { task.cancel() }
        let prefix = wholeArchive ? ".nspace-verify-" : ".nspace-selection-"
        for _ in 0..<1000 {
            if try f.contents(out).contains(where: { $0.hasPrefix(prefix) }) { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let moved = f.url("moved")
        try #require(f.contents(out).contains(where: { $0.hasPrefix(prefix) }))
        try FileManager.default.moveItem(at: out, to: moved)
        try f.write("output/keep")
        do {
            let actual = try await task.value
            let suffix = wholeArchive ? "1499" : "dir/1499"
            #expect(FileManager.default.fileExists(atPath: actual.appendingPathComponent(suffix).path))
        } catch is ArchiveError {
            #expect(try f.contents(moved).isEmpty)
        }
        #expect(try f.contents(out) == ["keep"])
        #expect(try Data(contentsOf: f.url("move.tar")) == tar)
    }
}
