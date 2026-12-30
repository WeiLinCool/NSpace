import Foundation
import Testing
import ArchiveEngine
import NSpaceContracts

/// 只使用公开契约。压缩工具的工作目录和所有读写都在本次夹具中。
@Suite struct ArchiveBrowsingTests {
    private let engine = ArchiveEngineNode()

    final class Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-archive-\(UUID().uuidString)", isDirectory: true)
        var out: URL { root.appendingPathComponent("output", isDirectory: true) }

        init() throws {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func url(_ name: String) -> URL { root.appendingPathComponent(name) }

        func write(_ name: String, _ data: Data = Data("hello".utf8)) throws {
            try ArchiveEngineTests.write(data, to: url(name))
        }

        func run(_ tool: String, _ arguments: [String], stdout: String? = nil) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/" + tool)
            process.arguments = arguments
            process.currentDirectoryURL = root
            process.environment = ["COPYFILE_DISABLE": "1", "LC_ALL": "en_US.UTF-8"]
            process.standardInput = FileHandle.nullDevice
            var handle: FileHandle?
            if let stdout {
                try write(stdout, Data())
                handle = try FileHandle(forWritingTo: url(stdout))
            }
            defer { try? handle?.close() }
            process.standardOutput = handle ?? FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }

        func contents(_ folder: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        }
    }

    @Test func zipImplicitParentsAndExactSelection() async throws {
        let f = try Fixture()
        let first = "中文 文件/子目录/ [a]*?.txt"
        let other = "中文 文件/子目录/ abc.txt"
        let data = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
        try f.write(first, data)
        try f.write(other)
        try f.write("中文 文件/另一个.txt")
        try f.run("zip", ["-q", "-D", "测试 包.zip", first, other, "中文 文件/另一个.txt"])
        let listing = try await engine.browse(f.url("测试 包.zip"))
        #expect(listing.format == .zip)
        #expect(listing.children().map(\.name) == ["中文 文件"])
        #expect(listing.children(of: "中文 文件").count == 2)
        let child = try #require(listing.children(of: "中文 文件/子目录").first { $0.path == first })
        #expect(!child.isDirectory && !child.isEncrypted)
        #expect(child.size == Int64(data.count))
        #expect(child.name == " [a]*?.txt")
        #expect(child.parentPath == "中文 文件/子目录")
        #expect(try f.contents(f.out).isEmpty)
        let wrapper = try await engine.extractSelected([child.path], from: listing, to: f.out)
        #expect(wrapper.lastPathComponent == "测试 包")
        #expect(try Data(contentsOf: wrapper.appendingPathComponent(first)) == data)
        #expect(try f.contents(wrapper.appendingPathComponent("中文 文件")) == ["子目录"])
        #expect(try f.contents(wrapper.appendingPathComponent(child.parentPath)) == [child.name])
    }

    @Test(arguments: ["tar", "tar.gz", "tbz2", "txz"])
    func tarFamiliesPreserveEmptyDirectoriesAndDeduplicateSelection(ext: String) async throws {
        let f = try Fixture()
        try f.write("树/子 目录/1")
        try f.write("树/子 目录/2")
        try f.write("树/子 目录相邻/3")
        try FileManager.default.createDirectory(at: f.url("树/空"), withIntermediateDirectories: true)
        let option = ["tar": "-cf", "tar.gz": "-czf", "tbz2": "-cjf", "txz": "-cJf"][ext]!
        let archive = "tar 包." + ext
        try f.run("tar", [option, archive, "./树"])
        let listing = try await engine.browse(f.url(archive))
        #expect(listing.children().map(\.name) == ["树"])
        #expect(listing.children(of: "树").allSatisfy { $0.isDirectory })
        let wrapper = try await engine.extractSelected(["树/子 目录", "树/子 目录/1", "树/空"],
                                                       from: listing, to: f.out, maxBytes: 10)
        #expect(wrapper.lastPathComponent == "tar 包")
        #expect(try f.contents(wrapper.appendingPathComponent("树")).count == 2)
        #expect(try f.contents(wrapper.appendingPathComponent("树/空")).isEmpty)
        #expect(try f.contents(wrapper.appendingPathComponent("树/子 目录")) == ["1", "2"])
        #expect(try Data(contentsOf: wrapper.appendingPathComponent("树/子 目录/1")) == Data("hello".utf8))
    }

    @Test(arguments: ["gz", "bz2", "Z"])
    func streamUsesArchiveStemAndEnforcesActualBytes(ext: String) async throws {
        let f = try Fixture()
        let name = "数据 包.txt"
        let data = Data(repeating: 65, count: 300_000)
        try f.write("ignored", data)
        let path = name + "." + ext
        let tool = ["gz": "gzip", "bz2": "bzip2", "Z": "compress"][ext]!
        if ext == "Z" {
            try f.run(tool, ["-f", "ignored"])
            try FileManager.default.moveItem(at: f.url("ignored.Z"), to: f.url(path))
        } else {
            try f.run(tool, ["-c", "ignored"], stdout: path)
        }
        let listing = try await engine.browse(f.url(path))
        #expect(listing.entries.map(\.name) == [name])
        await #expect(throws: ArchiveError.self) {
            try await engine.extractSelected([name], from: listing, to: f.out, maxBytes: 299_999)
        }
        #expect(try f.contents(f.out).isEmpty)
        let wrapper = try await engine.extractSelected([name], from: listing, to: f.out, maxBytes: 300_000)
        #expect(try Data(contentsOf: wrapper.appendingPathComponent(name)) == data)
    }

    @Test func encryptedZipRequiresCorrectPassword() async throws {
        let f = try Fixture()
        try f.write("private")
        try f.run("zip", ["-q", "-P", "test-only", "pw.zip", "private"])
        let listing = try await engine.browse(f.url("pw.zip"))
        #expect(listing.entries.first?.isEncrypted == true)
        for password in [nil, "incorrect"] {
            await #expect(throws: ArchiveError.self) {
                try await engine.extractSelected(["private"], from: listing, to: f.out, password: password)
            }
            #expect(try f.contents(f.out).isEmpty)
        }
        let wrapper = try await engine.extractSelected(["private"], from: listing, to: f.out,
                                                       password: "test-only")
        #expect(try Data(contentsOf: wrapper.appendingPathComponent("private")) == Data("hello".utf8))
    }
}

extension ArchiveBrowsingTests {
    /// 直接生成 ustar 记录，避免被打包工具修正危险名称，全程不把这些名字用于夹具路径。
    static func header(_ name: String, type: String = "0", size: Int64 = 0) -> Data {
        var header = Data(repeating: 0, count: 512)
        func put(_ offset: Int, _ value: String) {
            header.replaceSubrange(offset..<(offset + value.utf8.count), with: value.utf8)
        }
        put(0, name)
        put(100, "0000600")
        put(108, "0000000")
        put(116, "0000000")
        if size >= 1 << 33 {
            header[124] = 0x80 // tar 的 base-256 大尺寸字段
            withUnsafeBytes(of: size.bigEndian) { header.replaceSubrange(128..<136, with: $0) }
        } else {
            put(124, String(format: "%011llo", size))
        }
        put(136, "00000000000")
        put(148, "        ")
        put(156, type)
        if type == "1" || type == "2" { put(157, "../outside") }
        put(257, "ustar")
        put(263, "00")
        let sum = header.reduce(0) { $0 + Int($1) }
        put(148, String(format: "%06o", sum) + "\0 ")
        return header
    }

    @Test func rejectUnsafeOrAmbiguousTarPathsAndSpecialFiles() async throws {
        let f = try Fixture()
        let invalid = [
            Self.header("../outside"), Self.header("/absolute"),
            Self.header("folder/../../escape"), Self.header("C:/evil"),
            Self.header("back\\slash"), Self.header("folder/\u{301}/../escape"),
            Self.header("a\nb"), Self.header("a", type: "1"),
            Self.header("a", type: "2") + Self.header("a/nested"),
            Self.header("pipe", type: "6"),
            Self.header("a") + Self.header("./a"),
            Self.header("a") + Self.header("a/b"), Self.header("b/c") + Self.header("b"),
        ]
        for (i, data) in invalid.enumerated() {
            let name = "\(i).tar"
            try f.write(name, data + Data(repeating: 0, count: 1024))
            await #expect(throws: ArchiveError.self, "无效条目 \(i)") {
                try await engine.browse(f.url(name))
            }
        }
        #expect(try f.contents(f.out).isEmpty)
    }

    @Test func zipSymlinkAndLinkedDestinationAreRejected() async throws {
        let f = try Fixture()
        try f.write("real/folder/sentinel")
        try FileManager.default.createSymbolicLink(at: f.url("alias"), withDestinationURL: f.url("real"))
        try f.run("zip", ["-q", "-y", "linked.zip", "alias"])
        await #expect(throws: ArchiveError.self) { try await engine.browse(f.url("linked.zip")) }
        try f.run("zip", ["-q", "safe.zip", "real/folder/sentinel"])
        let listing = try await engine.browse(f.url("safe.zip"))
        for destination in ["alias", "alias/folder", "real/folder/sentinel", "missing"] {
            await #expect(throws: ArchiveError.self) {
                try await engine.extractSelected(["real"], from: listing, to: f.url(destination))
            }
        }
        #expect(try f.contents(f.url("real")) == ["folder"])
        #expect(try f.contents(f.url("real/folder")) == ["sentinel"])
        #expect(!FileManager.default.fileExists(atPath: f.url("missing").path))
    }

    @Test func concurrentExtractNeverReplacesExistingFilesOrLinks() async throws {
        let f = try Fixture()
        try f.write("output/tree", Data("preserve".utf8))
        try f.write("other/sentinel")
        try FileManager.default.createSymbolicLink(at: f.url("output/tree 2"), withDestinationURL: f.url("other"))
        try f.write("tree/a")
        try f.run("zip", ["-q", "tree.zip", "tree/a"])
        let listing = try await engine.browse(f.url("tree.zip"))
        let out = f.out
        async let first = engine.extractSelected(["tree/a"], from: listing, to: out)
        async let second = engine.extractSelected(["tree/a"], from: listing, to: out)
        let results = try await [first, second]
        #expect(results.map(\.lastPathComponent).sorted() == ["tree 3", "tree 4"])
        #expect(try f.contents(out) == ["tree", "tree 2", "tree 3", "tree 4"])
        #expect(try Data(contentsOf: f.url("output/tree")) == Data("preserve".utf8))
        #expect(try f.contents(f.url("other")) == ["sentinel"])
        for result in results {
            #expect(try Data(contentsOf: result.appendingPathComponent("tree/a")) == Data("hello".utf8))
        }
    }

    @Test func rejectStaleInvalidOrOverBudgetSelection() async throws {
        let f = try Fixture()
        try f.write("folder/one")
        try f.write("folder/two")
        try f.run("zip", ["-q", "tree.zip", "folder/one", "folder/two"])
        let archive = f.url("tree.zip")
        let listing = try await engine.browse(archive)
        for selection in [[], ["folder/one", "missing"], ["../folder"], ["/folder"], ["folder/*"]] {
            await #expect(throws: ArchiveError.self) {
                try await engine.extractSelected(selection, from: listing, to: f.out)
            }
        }
        await #expect(throws: ArchiveError.self) {
            try await engine.extractSelected(["folder"], from: listing, to: f.out, maxBytes: 9)
        }
        try f.write("tree.zip", Data("changed".utf8))
        await #expect(throws: ArchiveError.self) {
            try await engine.extractSelected(["folder"], from: listing, to: f.out)
        }
        #expect(try f.contents(f.out).isEmpty)
    }

    @Test func malformedMissingAndUnsupportedSources() async throws {
        let f = try Fixture()
        for bad in ["broken.zip", "broken.tar", "broken.gz", "broken.txt"] {
            try f.write(bad)
            await #expect(throws: ArchiveError.self) { try await engine.browse(f.url(bad)) }
        }
        let missing = f.url("missing.tar")
        await #expect(throws: ArchiveError.self) { try await engine.browse(missing) }
        #expect(!ArchiveEngineNode.canBrowse(f.url("bad.txt")))
        #expect(ArchiveEngineNode.canBrowse(f.url("ok.tar.XZ")))
        #expect(try f.contents(f.out).isEmpty)
    }

    @Test func corruptedZipDataRollsBackEarlierSelection() async throws {
        let f = try Fixture()
        let payload = Data("second file distinct payload".utf8)
        try f.write("a")
        try f.write("b", payload)
        try f.run("zip", ["-0q", "bad.zip", "a", "b"])
        var data = try Data(contentsOf: f.url("bad.zip"))
        let offset = try #require(data.range(of: payload)?.lowerBound)
        data[offset] ^= 1
        try f.write("bad.zip", data)
        let listing = try await engine.browse(f.url("bad.zip"))
        await #expect(throws: ArchiveError.self) {
            try await engine.extractSelected(["a", "b"], from: listing, to: f.out)
        }
        #expect(try f.contents(f.out).isEmpty)
    }

    @Test func bigDirectoryAndCancellation() async throws {
        let f = try Fixture()
        var data = Data()
        for i in 0..<5_000 { data.append(Self.header("folder/\(i)")) }
        data.append(Data(repeating: 0, count: 1024))
        try f.write("large.tar", data)
        let url = f.url("large.tar")
        let listing = try await engine.browse(url)
        #expect(listing.children(of: "folder").count == 5_000)
        #expect(listing.entries.count == 5_001)
        let out = f.out
        let task = Task { try await engine.extractSelected(["folder"], from: listing, to: out) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try f.contents(out).isEmpty)
        let wrapper = try await engine.extractSelected(["folder/4999"], from: listing, to: out)
        #expect(try f.contents(wrapper.appendingPathComponent("folder")) == ["4999"])
    }

    @Test func singleXZWithoutCommandLineXZ() async throws {
        let f = try Fixture()
        try f.write("item")
        try f.run("tar", ["--format=ustar", "-cJf", "wrapped.xz", "item"])
        let listing = try await engine.browse(f.url("wrapped.xz"))
        #expect(listing.entries.map(\.name) == ["wrapped"])
        let wrapper = try await engine.extractSelected(["wrapped"], from: listing, to: f.out)
        let data = try Data(contentsOf: wrapper.appendingPathComponent("wrapped"))
        #expect(data.starts(with: "item".utf8))
    }

    @Test func oversizedCompressedTarIsRejectedBeforeDecoding() async throws {
        let f = try Fixture()
        try f.write("huge.tar", Self.header("oversize", size: 8_589_934_593))
        try f.run("gzip", ["-c", "huge.tar"], stdout: "huge.tgz")
        do {
            _ = try await engine.browse(f.url("huge.tgz"))
            Issue.record("声明超限应立即失败")
        } catch let error as ArchiveError {
            #expect(error.localizedDescription.contains("超过"))
        }
        #expect(try f.contents(f.out).isEmpty)
    }
}

extension ArchiveBrowsingTests {
    @Test func emptyArchivesAndZeroLengthContent() async throws {
        let f = try Fixture()
        try f.write("empty.zip", Data([0x50, 0x4b, 5, 6]) + Data(repeating: 0, count: 18))
        try f.write("empty.tar", Data(repeating: 0, count: 1024))
        for name in ["empty.zip", "empty.tar"] {
            let listing = try await engine.browse(f.url(name))
            #expect(listing.entries.isEmpty)
        }
        try f.write("empty", Data())
        try f.run("gzip", ["-c", "empty"], stdout: "empty.gz")
        let listing = try await engine.browse(f.url("empty.gz"))
        #expect(listing.entries.map(\.name) == ["empty"])
        let wrapper = try await engine.extractSelected(["empty"], from: listing, to: f.out, maxBytes: 0)
        #expect(try Data(contentsOf: wrapper.appendingPathComponent("empty")).isEmpty)
    }

    @Test func traversalInZipIsRejectedBeforeWriting() async throws {
        let f = try Fixture()
        try f.write("abcdefg")
        try f.run("zip", ["-q", "escape.zip", "abcdefg"])
        var data = try Data(contentsOf: f.url("escape.zip"))
        while let range = data.range(of: Data("abcdefg".utf8)) {
            data.replaceSubrange(range, with: "../evil".utf8)
        }
        try f.write("escape.zip", data)
        await #expect(throws: ArchiveError.self) { try await engine.browse(f.url("escape.zip")) }
        #expect(try f.contents(f.out).isEmpty)
    }
}

extension ArchiveBrowsingTests {
    @Test func wholeArchiveKeepsExistingFilesAndDirectories() async throws {
        let f = try Fixture()
        try f.write("output/tree/keep")
        try f.write("output/note.txt", Data("preserved".utf8))
        try f.write("tree/inner")
        try f.write("note.txt")
        try f.run("zip", ["-q", "files.zip", "tree/inner", "note.txt"])
        let spec = OperationSpec(kind: .extract, sources: [f.url("files.zip")],
                                 archiveOptions: ArchiveOptions(extractInto: f.out, createWrapper: false))
        let result = try await engine.execute(spec, context: ArchiveEngineTests.ctx())
        #expect(result.createdURLs.map(\.lastPathComponent).sorted() == ["note 2.txt", "tree 2"])
        #expect(try f.contents(f.url("output/tree")) == ["keep"])
        #expect(try f.contents(f.url("output/tree 2")) == ["inner"])
        #expect(try Data(contentsOf: f.url("output/note.txt")) == Data("preserved".utf8))
        #expect(try Data(contentsOf: f.url("output/note 2.txt")) == Data("hello".utf8))
    }

    @Test func zipDirectoryBudgetAndTruncatedRecords() async throws {
        let f = try Fixture()
        var record = Data([0x50, 0x4b, 5, 6]) + Data(repeating: 0, count: 18)
        record[15] = 3 // 48 MiB 中央目录
        try f.write("oversized.zip", record)
        do {
            _ = try await engine.browse(f.url("oversized.zip"))
            Issue.record("中央目录超限应立即失败")
        } catch let error as ArchiveError {
            #expect(error.localizedDescription.contains("过大"))
        }
        let malformed = [
            Data(repeating: 1, count: 60) + Data([0x50, 0x4b, 5, 6]),
            Data([0x50, 0x4b, 6, 7]) + Data(repeating: 0xff, count: 16) + record,
        ]
        for data in malformed {
            try f.write("malformed.zip", data)
            await #expect(throws: ArchiveError.self) { try await engine.browse(f.url("malformed.zip")) }
        }
    }
}
