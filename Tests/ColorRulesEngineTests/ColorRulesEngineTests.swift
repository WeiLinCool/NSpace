import Testing
import Foundation
import Synchronization
import UniformTypeIdentifiers
import NSpaceContracts
@testable import ColorRulesEngine

@Suite struct ColorRulesEngineTests {
    private func item(_ name: String, type: String? = nil, directory: Bool = false,
                      package: Bool = false, symlink: Bool = false, hidden: Bool = false) -> FileItem {
        // 真实 URL 刻意与显示名不一致且不存在，检测误用路径/文件系统取值。
        FileItem(url: URL(filePath: "/nspace-color-test/nonexistent", directoryHint: .notDirectory),
                 name: name, isDirectory: directory, isPackage: package, isSymlink: symlink,
                 isHidden: hidden, size: nil, modified: nil, created: nil, contentTypeID: type)
    }

    private func matches(_ match: ColorRule.Match, _ value: String, _ file: FileItem) throws -> Bool {
        let rules = try ColorRuleSet(rules: [ColorRule(match: match, value: value, color: .blue)])
        return rules.color(for: file) == .blue
    }

    @Test func fullNamePrefixContainsSuffixAndUnicode() throws {
        let file = item("项目-Cafe\u{301}.PDF")
        #expect(try matches(.nameIs, "项目-Café.pdf", file))
        #expect(try !matches(.nameIs, "项目-Café", file))
        #expect(try matches(.nameBegins, "项目-c", file))
        #expect(try matches(.nameContains, "AFÉ", file))
        #expect(try !matches(.nameBegins, "afé", file))
        #expect(try matches(.nameEnds, "fé.Pdf", file))
        #expect(try !matches(.nameEnds, "项目", file))
    }

    @Test func caseFoldingPreservesDiacriticsWhitespaceAndDotBoundaries() throws {
        let file = item("Straße-Καφές.ος")
        #expect(try matches(.nameIs, "STRASSE-ΚΑΦΈΣ.ΟΣ", file))
        #expect(try matches(.nameBegins, "STRASSE-", file))
        #expect(try matches(.nameContains, "ASSE-Καφέσ", file))
        #expect(try matches(.nameEnds, "ΈΣ.ΟΣ", file))
        #expect(try matches(.extensions, "*.ΟΣ,ß", file))
        #expect(try matches(.extensions, "ß", item("file.SS")))
        #expect(try !matches(.extensions, "ΟΣ", item(".ος")))
        #expect(try !matches(.nameContains, "καφες", file))
        #expect(try !matches(.nameIs, " STRASSE", item("Straße")))
        #expect(try matches(.nameIs, " STRASSE", item(" Straße")))
    }

    @Test func typeConformanceWinsOverExtensionAndFallbackIsPerFile() throws {
        let rules = try ColorRuleSet(rules: [
            ColorRule(match: .video, color: .red), ColorRule(match: .image, color: .orange),
            ColorRule(match: .audio, color: .green), ColorRule(match: .archive, color: .blue),
            ColorRule(match: .text, color: .purple)
        ])
        for id in ["public.mpeg-2-transport-stream", "public.avchd-mpeg-2-transport-stream"] {
            #expect(rules.color(for: item("stream.ts", type: id)) == .red)
        }
        for id in [nil, "public.source-code", "public.data", "dyn.test", "unknown.nspace-test"] {
            #expect(rules.color(for: item("index.ts", type: id)) == .purple)
        }
        for id in ["public.data", "unknown.nspace-test"] {
            #expect(rules.color(for: item("still.jpg", type: id)) == .orange)
            #expect(rules.color(for: item("stream.mts", type: id)) == .red)
            #expect(rules.color(for: item("index.ts", type: id)) == .purple)
        }
        #expect(rules.color(for: item("script.ts", type: "public.png")) == .orange)
        #expect(rules.color(for: item("no-extension", type: "public.c-source")) == .purple)
        #expect(rules.color(for: item("header.mov", type: "public.c-plus-plus-header")) == .purple)
        #expect(rules.color(for: item("script.py", type: "public.python-script")) == .purple)
        if !UTType.pdf.supertypes.isEmpty {
            #expect(rules.color(for: item("preview.jpg", type: "com.adobe.pdf")) == nil)
        }
        #expect(rules.color(for: item("source.c", type: "public.source-code", directory: true)) == nil)
        #expect(rules.color(for: item("source.c", type: "public.source-code", package: true)) == nil)

        // 即使系统不提供类型注册表，常见扩展名仍能单独匹配。
        for ext in ["c", "cpp", "h", "java", "zsh"] {
            #expect(rules.color(for: item("source." + ext)) == .purple)
        }
        #expect(rules.color(for: item("photo.CR2")) == .orange)
        // 只在本机注册了该类型时验继承关系，用相冲突的后缀排除仅靠扩展名过关。
        let cases: [(String, UTType, FileColor)] = [
            ("public.c-source", .text, .purple), ("public.c-plus-plus-source", .text, .purple),
            ("com.sun.java-source", .text, .purple), ("public.zsh-script", .text, .purple),
            ("com.canon.cr2-raw-image", .image, .orange), ("org.xiph.ogv", .movie, .red),
            ("org.xiph.flac", .audio, .green), ("org.tukaani.lzma-archive", .archive, .blue)
        ]
        for (id, parent, expected) in cases where UTType(id)?.conforms(to: parent) == true {
            #expect(rules.color(for: item("no-extension", type: id)) == expected)
            #expect(rules.color(for: item(expected == .red ? "x.jpg" : "x.mov", type: id)) == expected)
        }
    }

    @Test func restartPreservesUnicodeSpellingTypeAndRuleOrder() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ColorRulesStore(directory: dir)
        let exact = ColorRule(match: .typeIdentifier, value: " PUBLIC.MPEG-2-TRANSPORT-STREAM ", color: .red)
        let name = ColorRule(match: .nameContains, value: "Straße", color: .green)
        let source = ColorRule(match: .extensions, value: "ts, ΟΣ", color: .purple)
        let file = item("STRASSE.ts", type: "public.mpeg-2-transport-stream")
        for rule in [exact, name, source] { try await store.apply(.add(rule)) }
        #expect(try await store.load().color(for: file) == .red)
        try await store.apply(.move(name.id, to: 0))
        let restored = try await ColorRulesStore(directory: dir).load()
        #expect(restored.rules == [name, exact, source])
        #expect(restored.color(for: file) == .green)
        #expect(restored.color(for: item("notes.ος")) == .purple)
    }

    @Test func typeCacheBoundsLookupsIncludingMisses() {
        let calls = Mutex(0)
        let cache = FileKindCache { id in
            calls.withLock { $0 += 1 }
            return id == "test.image" ? .known(.image) : .useExtension
        }
        for _ in 0..<10_000 {
            _ = cache.resolve("test.image")
            _ = cache.resolve("test.unknown")
            _ = cache.resolve("public.data")
            _ = cache.resolve("dyn.synthetic")
        }
        #expect(calls.withLock { $0 } == 2)
        for i in 0..<FileKindCache.capacity { _ = cache.resolve("test.\(i)") }
        _ = cache.resolve("test.image")
        _ = cache.resolve("test.unknown")
        #expect(calls.withLock { $0 } == FileKindCache.capacity + 4)
    }

    @Test func extensionsUseDotBoundariesAndIgnoreCase() throws {
        let values = "*.tar.gz, .JPG，pdf;App；env, local"
        for name in ["A.TAR.gz", "B.jpg", "c.PdF", ".env.local"] {
            #expect(try matches(.extensions, values, item(name)))
        }
        for name in [".env", "jpg", "notjpg", "file.jpg.old", "tar.gz", "photo.jpeg"] {
            #expect(try !matches(.extensions, values, item(name)))
        }
        #expect(try !matches(.extensions, values, item("notes.pdf", directory: true)))
        #expect(try matches(.extensions, values, item("Demo.app", directory: true, package: true)))
    }

    @Test func metadataAndCommonTypes() throws {
        let package = item("Demo.app", directory: true, package: true)
        #expect(try matches(.package, "", package))
        #expect(try !matches(.folder, "", package))
        #expect(try !matches(.file, "", package))
        #expect(try matches(.file, "", item("README")))
        #expect(try matches(.folder, "", item("Books", directory: true)))
        #expect(try matches(.symlink, "", item("Books", symlink: true)))
        #expect(try !matches(.file, "", item("Books", symlink: true)))
        #expect(try matches(.hidden, "", item("Books", hidden: true)))
        #expect(try matches(.hidden, "", item(".env")))
        #expect(try !matches(.hidden, "", item("visible.txt")))
        #expect(try matches(.typeIdentifier, " COM.Adobe.PDF ", item("no-extension", type: "com.adobe.pdf")))
        #expect(try !matches(.typeIdentifier, "com.adobe.pdf", item("note.pdf")))
        #expect(try matches(.image, "", item("no-extension", type: "public.png")))
        #expect(try matches(.image, "", item("pic.HeIc")))
        #expect(try !matches(.image, "", item("pic.HeIc", directory: true)))
        #expect(try !matches(.video, "", item("pic.mov", type: "public.png")))
        #expect(try matches(.video, "", item("clip.MP4")))
        #expect(try matches(.audio, "", item("song.flac")))
        #expect(try matches(.archive, "", item("package.tar.gz")))
        #expect(try matches(.text, "", item("notes.md")))
    }

    @Test func invalidInputAndDisabledRules() throws {
        for value in ["", " ", ".", "*.", "...", "doc,,x", "doc.", "png jpg", "p?g", "a/b"] {
            let bad = ColorRule(match: .extensions, value: value, color: .green)
            #expect(!bad.isValid)
            #expect(throws: ColorRulesError.invalidRule) { try ColorRuleSet(rules: [bad]) }
        }
        for match in ColorRule.Match.allCases where match.requiresValue {
            #expect(!ColorRule(match: match, value: "  ", color: .blue).isValid)
        }
        #expect(!ColorRule(match: .typeIdentifier, value: "public.*", color: .red).isValid)
        let rule = ColorRule(match: .file, color: .pink, isEnabled: false)
        #expect(try ColorRuleSet(rules: [rule]).color(for: item("x")) == nil)
        #expect(throws: ColorRulesError.invalidRule) { try ColorRuleSet(rules: [rule, rule]) }
    }

    private func fixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "nspace-uitest-colors-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    @Test func priorityEditDisableDeleteAndReload() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ColorRulesStore(directory: dir)
        let file = item("notes.txt")
        let generic = ColorRule(match: .file, color: .blue)
        let special = ColorRule(match: .extensions, value: "txt", color: .orange)
        #expect(try await store.load().rules.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        try await store.apply(.add(generic))
        let before = try await store.apply(.add(special))
        #expect(before.color(for: file) == .blue)
        let after = try await store.apply(.move(special.id, to: 0))
        #expect(after.color(for: file) == .orange)
        #expect(before.color(for: file) == .blue)
        let edited = ColorRule(id: special.id, match: .nameBegins, value: "n", color: .red, isEnabled: false)
        #expect(try await store.apply(.update(edited)).color(for: file) == .blue)
        #expect(try await store.apply(.enableAll(false)).color(for: file) == nil)
        let restarted = ColorRulesStore(directory: dir)
        let restored = try await restarted.load()
        #expect(restored.rules == [edited, generic])
        #expect(!restored.isEnabled)
        #expect(try await restarted.apply(.enableAll(true)).color(for: file) == .blue)
        #expect(try await restarted.apply(.remove(generic.id)).color(for: file) == nil)
        try await restarted.apply(.remove(edited.id))
        #expect(try await ColorRulesStore(directory: dir).load().rules.isEmpty)
    }

    @Test func invalidMutationDoesNotChangeLastGoodSnapshot() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ColorRulesStore(directory: dir)
        let original = ColorRule(match: .folder, color: .purple)
        try await store.apply(.add(original))
        let bad = ColorRule(id: original.id, match: .nameContains, value: "", color: .red)
        await #expect(throws: ColorRulesError.invalidRule) { try await store.apply(.update(bad)) }
        await #expect(throws: ColorRulesError.invalidChange) { try await store.apply(.move(original.id, to: 1)) }
        await #expect(throws: ColorRulesError.invalidChange) { try await store.apply(.remove(UUID())) }
        await #expect(throws: ColorRulesError.invalidChange) {
            try await store.apply(.update(ColorRule(match: .video, color: .green)))
        }
        #expect(try await store.load().rules == [original])
        #expect(try await ColorRulesStore(directory: dir).load().rules == [original])
    }

    @Test func unreadableOrFutureArchiveNeverOverwritten() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("color-rules.json")
        for (bytes, error) in [(Data("broken".utf8), ColorRulesError.unreadable),
                               (Data(#"{"version":8,"rules":[],"isEnabled":true}"#.utf8), .unsupportedVersion)] {
            try bytes.write(to: file)
            let store = ColorRulesStore(directory: dir)
            await #expect(throws: error) { try await store.apply(.add(ColorRule(match: .file, color: .red))) }
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test func failedWriteRetainsProjectionAndCanBeRetried() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ColorRulesStore(directory: dir)
        _ = try await store.load()
        // 同名空目录阻止原子替换；即使测试进程有较高权限也可稳定触发。
        let obstruction = dir.appendingPathComponent("color-rules.json")
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: false)
        let rule = ColorRule(match: .folder, color: .indigo)
        let dirty = try await store.apply(.add(rule))
        #expect(dirty.saveError == .saveFailed)
        #expect(dirty.color(for: item("docs", directory: true)) == .indigo)
        try FileManager.default.removeItem(at: obstruction)
        #expect(try await store.apply(.retrySave).saveError == nil)
        #expect(try await ColorRulesStore(directory: dir).load().rules == [rule])
    }
}
