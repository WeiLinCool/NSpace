import AppKit
import Testing
@testable import NSpaceApp

@Suite(.serialized)
struct PathEditorFieldTests {
    private struct Fixture {
        let root = URL.temporaryDirectory.appending(path: "nspace-uitest-path-\(UUID())", directoryHint: .isDirectory)

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }

        func folder(_ name: String) throws -> URL {
            let url = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            try Data(name.utf8).write(to: url.appending(path: "marker.txt"))
            return url
        }

        func check(_ url: URL, _ name: String) throws {
            try #require(url.deletingLastPathComponent().resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path)
            #expect(url.lastPathComponent == name)
            let data = try Data(contentsOf: url.appending(path: "marker.txt"))
            #expect(data == Data(name.utf8))
        }

        func checkInput(_ input: String, _ name: String) throws {
            let result = PathEditorField.resolve(input, base: root)
            guard case .directory(let url) = result else {
                Issue.record("Input \(input.debugDescription) resolved to \(result)")
                return
            }
            try check(url, name)
        }
    }

    @Test func exactNamesAndClipboardForms() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let plain = try f.folder("Space")
        let spaced = try f.folder("Space ")
        for name in ["Space  ", "  Space", "  Space   ", "Space\t", "Space\u{00a0}", "   "] {
            let folder = try f.folder(name)
            for input in [name, folder.path, folder.absoluteString, name.replacingOccurrences(of: " ", with: "\\ ")] {
                try f.checkInput(input, name)
            }
        }
        for input in [spaced.path, "Space ", "./Space ", spaced.path + "/", spaced.path + "\r\n",
                      "  " + spaced.path, "  'Space '  ",
                      "file://" + spaced.path, "file://" + plain.path + "%20", plain.path + "%20",
                      plain.path + "\\ ", "'Space '", "\"\(spaced.path)\""] {
            try f.checkInput(input, "Space ")
        }
        // 同名的字面量存在时，转义、解码、去引号、去换行都必须让位。
        for name in ["Space\\ ", "Space%20", "'Space '", "Space\n"] {
            _ = try f.folder(name)
            try f.checkInput(name, name)
        }
        _ = try f.folder("中文 ")
        let literal = try f.folder("中文%20")
        try f.checkInput("file://" + literal.path, "中文 ")
        try f.checkInput(literal.absoluteString, "中文%20")
        try f.check(plain, "Space")
        try f.check(spaced, "Space ")
    }

    @Test func ordinaryPathsAndInvalidSpellings() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let folder = try f.folder("中文 My Folder")
        for input in [folder.path, folder.path + "\n", folder.path + "\r\n", "  \(folder.path)  ",
                      folder.absoluteString, "file://" + folder.path, "'\(folder.path)'",
                      "./中文 My Folder", "中文 My\\ Folder"] {
            try f.checkInput(input, "中文 My Folder")
        }
        let plain = try f.folder("Space")
        for input in [" Space", "Space ", plain.path + "  ", plain.path + "\\", "Space\\ ",
                      "file://" + plain.path + "%20", "Space%20", "'Space '", "Missing"] {
            #expect(PathEditorField.resolve(input, base: f.root) == .notFound)
        }
        #expect(PathEditorField.resolve("", base: f.root) == .empty)
        #expect(PathEditorField.resolve("   \n  ", base: f.root) == .empty)
        // URL 中 %20 明确表示空格，目标缺失时不能落到名字包含字面量 %20 的邻居。
        let percent = try f.folder("Space%20")
        #expect(PathEditorField.resolve("file://" + percent.path, base: f.root) == .notFound)
        try f.checkInput(percent.absoluteString, "Space%20")

        let file = f.root.appending(path: "note ", directoryHint: .notDirectory)
        try Data("old".utf8).write(to: f.root.appending(path: "note"))
        try Data("new".utf8).write(to: file)
        let result = PathEditorField.resolve(file.absoluteString, base: f.root)
        guard case .file(let resolved) = result else {
            Issue.record("Expected a file, got \(result)")
            return
        }
        #expect(try Data(contentsOf: resolved) == Data("new".utf8))
    }

    @MainActor
    @Test func submitFromTypingPasteDropAndTab() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let plain = try f.folder("Space")
        let spaced = try f.folder("Space ")
        let browser = BrowserState(url: plain)
        let field = PathEditorField()
        field.baseDirectory = { browser.current }
        let editor = NSTextView()
        var commits = 0
        var errors = 0
        field.onCommit = { browser.navigate(to: $0); commits += 1 }
        field.onInvalid = { _ in errors += 1 }
        field.onCancel = { Issue.record("Unexpected cancellation") }
        field.onRevealFile = { _ in Issue.record("Unexpected file reveal") }

        func enter(valid: Bool = true) async throws {
            let before = commits + errors
            let previous = browser.current
            let raw = field.stringValue
            let handled = field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            try #require(handled)
            let deadline = ContinuousClock.now + .seconds(3)
            while commits + errors == before, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(commits + errors == before + 1)
            if valid {
                try f.check(browser.current, "Space ")
                try f.check(plain, "Space")
                browser.navigate(to: plain)
            } else {
                #expect(browser.current == previous)
                #expect(field.stringValue == raw)
                #expect(!field.isHidden)
            }
        }

        // 无窗口，直接模拟单字符输入和整段替换，提交走控件实际的异步 Enter 分支。
        field.beginEditing(with: plain.path)
        field.stringValue += " "
        field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await enter()
        field.beginEditing(with: plain.path)
        editor.string = field.stringValue
        editor.selectAll(nil)
        editor.insertText(spaced.path, replacementRange: editor.selectedRange())
        field.stringValue = editor.string
        field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(field.stringValue == spaced.path)
        try await enter()

        let board = NSPasteboard(name: .init("nspace-uitest-path-\(UUID())"))
        defer { board.releaseGlobally() }
        try #require(board.writeObjects([spaced as NSURL]))
        field.beginEditing(with: plain.path)
        try #require(field.acceptDrop(from: board))
        #expect(field.stringValue == spaced.path)
        try await enter()

        field.beginEditing(with: spaced.path)
        let tab = field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:)))
        #expect(tab && field.stringValue == spaced.path + "/")
        try await enter()

        field.beginEditing(with: spaced.path + " ")
        try await enter(valid: false)
        #expect(errors == 1)
        field.stringValue.removeLast()
        try await enter()
        #expect(commits == 5)
    }
}
