import AppKit
import SearchEngine
import Testing
@testable import NSpaceApp

/// 隐藏窗口中的真实 field editor / 结果表。防抖和查询流分别放行，不依赖 Spotlight 或机器速度。
@MainActor
@Suite(.serialized)
struct SearchPanelRegressionTests {
    @MainActor
    private final class Queries {
        typealias Stream = AsyncStream<[SearchHit]>
        var waits: [CheckedContinuation<Void, Never>] = []
        var requests: [SearchRequest] = []
        var streams: [Stream.Continuation] = []
        var opened: [URL] = []

        func search(_ request: SearchRequest) -> Stream {
            let (stream, continuation) = Stream.makeStream()
            requests.append(request)
            streams.append(continuation)
            return stream
        }

        func debounce() async {
            // 故意忽略取消，允许一轮已过期的防抖在新结果之后才返回。
            await withCheckedContinuation { waits.append($0) }
        }
    }

    /// 离屏表格没有窗口服务器的鼠标跟踪。固定双击时的行号，经真实表格的 target / doubleAction 分派。
    private final class ClickedRowTable: NSTableView {
        override var clickedRow: Int { 0 }
    }

    @MainActor
    private final class Fixture {
        let queries = Queries()
        let controller: SearchPanelController
        let field: NSTextField
        let table: NSTableView
        let empty: NSTextField
        let root = URL.temporaryDirectory.appending(path: "nspace-uitest-search-\(UUID())", directoryHint: .isDirectory)
        var revealed: [URL] = []
        var stashed: [URL] = []
        var window: NSWindow { controller.window }

        init() throws {
            _ = NSApplication.shared
            let panel = SearchPanelController(search: queries.search, debounce: queries.debounce,
                                              openFile: { [queries] in queries.opened.append($0) })
            controller = panel
            let content = try #require(panel.window.contentView)
            content.layoutSubtreeIfNeeded()
            field = try #require(content.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
            let scroll = try #require(content.subviews.compactMap { $0 as? NSScrollView }.first)
            table = try #require(scroll.documentView as? NSTableView)
            empty = try #require(content.subviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == L10n.t("search.empty") })
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            configure()
        }

        func configure(global: Bool = false, directory: URL? = nil) {
            controller.configure(scopeGlobal: global, currentDirectory: directory ?? root,
                                 onReveal: { [unowned self] in revealed.append($0) },
                                 onStash: { [unowned self] in stashed += $0 })
            #expect(window.makeFirstResponder(field))
        }

        func close() {
            #expect(!window.isVisible)
            window.cancelOperation(nil)
            queries.waits.forEach { $0.resume() }
            queries.streams.forEach { $0.finish() }
            window.close()
            try? FileManager.default.removeItem(at: root)
        }

        func file(_ relative: String) throws -> SearchHit {
            let url = root.appending(path: relative, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            return SearchHit(url: url, name: url.lastPathComponent, isDirectory: false,
                             size: 0, modified: nil, contentTypeID: "public.text")
        }

        func replace(_ query: String) throws {
            try #require(window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(query, replacementRange: editor.selectedRange())
            try #require(editor.string == query)
        }

        func event(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }

        func key(_ code: UInt16 = 36, _ text: String = "\r", flags: NSEvent.ModifierFlags = []) throws {
            let event = try event(code, text, flags)
            if flags.contains(.command) {
                #expect(window.performKeyEquivalent(with: event))
            } else {
                window.sendEvent(event)
            }
        }

        func rightClick() throws -> NSEvent {
            let point = table.convert(NSPoint(x: 24, y: table.rect(ofRow: 0).midY), to: nil)
            return try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        func doubleClick() throws {
            let action = try #require(table.doubleAction)
            #expect(NSApp.sendAction(action, to: table.target, from: ClickedRowTable()))
        }

        func choose(_ action: String, index: Int? = nil, title: String? = nil) throws {
            let control = try #require(window.contentView?.subviews.compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString(action) && (title == nil || $0.title == title) })
            if let index {
                let popup = try #require(control as? NSPopUpButton)
                popup.selectItem(at: index)
            } else {
                control.state = control.state == .on ? .off : .on
            }
            #expect(control.sendAction(control.action, to: control.target))
        }

        func perform(_ key: String, in menu: NSMenu) throws {
            let item = try #require(menu.items.first { $0.title == L10n.t(key) })
            let action = try #require(item.action)
            #expect(NSApp.sendAction(action, to: item.target, from: item))
        }

        func until(at location: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { await Task.yield() }
            try #require(condition(), sourceLocation: location)
        }

        func release(_ query: String) async throws -> Queries.Stream.Continuation {
            try await until { !self.queries.waits.isEmpty }
            let index = queries.requests.count
            queries.waits.removeLast().resume()
            try await until { self.queries.streams.count > index }
            try #require(queries.requests[index].query == query)
            return queries.streams[index]
        }

        func seed(_ query: String, _ hit: SearchHit) async throws -> Queries.Stream.Continuation {
            try replace(query)
            let stream = try await release(query)
            stream.yield([hit])
            try await until { self.table.numberOfRows == 1 }
            table.selectRowIndexes([0], byExtendingSelection: false)
            try #require(controller.uiTestSelectedPath == hit.url.path)
            return stream
        }
    }

    @Test func replacingSelectedHitBlocksEarlyReturnAndAllowsSlowResult() async throws {
        let f = try Fixture()
        defer { f.close() }
        let alpha = try f.file("Alpha/AlphaUnique.txt")
        let inside = try f.file("Alpha/inside/Alpha-insideUnique.txt")
        let old = try await f.seed("AlphaUnique", alpha)
        old.yield([alpha]) // 已排入流，尚未在主线程处理
        try f.replace("insideUnique")
        #expect(f.table.numberOfRows == 0)
        #expect(f.table.selectedRow == -1)
        #expect(f.controller.isSearching && f.empty.isHidden)
        try f.key()
        #expect(f.revealed.isEmpty)
        try await f.until { !f.queries.waits.isEmpty }
        #expect(f.queries.requests.count == 1)
        #expect(f.table.numberOfRows == 0)
        try f.key(flags: .command)
        #expect(f.revealed.isEmpty)
        let current = try await f.release("insideUnique")
        try f.key()
        #expect(f.revealed.isEmpty)
        #expect(f.controller.isSearching && f.empty.isHidden)
        current.yield([inside])
        current.finish()
        await f.controller.searchTask?.value
        #expect(f.controller.uiTestResultPaths == [inside.url.path])
        #expect(!f.controller.isSearching)
        #expect(f.revealed.isEmpty)
        try f.key()
        #expect(f.revealed == [inside.url])
    }

    @Test func arrowsAndTableReturnOnlyUseCurrentStreamSelection() async throws {
        let f = try Fixture()
        defer { f.close() }
        let alpha = try f.file("AlphaUnique.txt")
        let inside = try f.file("insideUnique.txt")
        let second = try f.file("insideUnique-2.txt")
        let flags: NSEvent.ModifierFlags = [.numericPad, .function]
        _ = try await f.seed("AlphaUnique", alpha)
        try f.replace("insideUnique")
        try f.key(125, "\u{F701}", flags: flags)
        #expect(f.window.firstResponder === f.field.currentEditor())
        #expect(f.table.selectedRow == -1)
        try #require(f.window.makeFirstResponder(f.table))
        try f.key()
        try f.key(76, "\u{3}", flags: .command)
        try f.key(31, "o", flags: .command)
        #expect(f.revealed.isEmpty && f.queries.opened.isEmpty)
        try #require(f.window.makeFirstResponder(f.field))
        let stream = try await f.release("insideUnique")
        stream.yield([second])
        try await f.until { f.table.numberOfRows == 1 }
        try f.key(125, "\u{F701}", flags: flags)
        #expect(f.window.firstResponder === f.table)
        #expect(f.controller.uiTestSelectedPath == second.url.path)
        try f.key(126, "\u{F700}", flags: flags)
        #expect(f.window.firstResponder === f.field.currentEditor())
        try f.key(125, "\u{F701}", flags: flags)
        stream.yield([inside])
        try await f.until { f.table.numberOfRows == 2 }
        #expect(f.controller.uiTestSelectedPath == second.url.path)
        try f.key()
        #expect(f.revealed == [second.url])
    }

    @Test func doubleClickDragAndRetainedMenuCannotUseSupersededRow() async throws {
        let f = try Fixture()
        defer { f.close() }
        let old = try f.file("AlphaUnique.txt")
        let new = try f.file("insideUnique.txt")
        _ = try await f.seed("AlphaUnique", old)
        let rightClick = try f.rightClick()
        let stale = try #require(f.table.menu(for: rightClick))
        try f.replace("insideUnique")
        #expect(f.table.menu(for: rightClick) == nil)
        #expect(f.controller.tableView(f.table, pasteboardWriterForRow: 0) == nil)
        try f.doubleClick()
        try f.perform("menu.open", in: stale)
        try f.perform("search.addToStash", in: stale)
        #expect(f.queries.opened.isEmpty && f.stashed.isEmpty)
        let current = try await f.release("insideUnique")
        current.yield([new])
        try await f.until { f.table.numberOfRows == 1 }
        try f.perform("search.reveal", in: stale)
        #expect(f.revealed.isEmpty)
        try f.doubleClick()
        let menu = try #require(f.table.menu(for: rightClick))
        try f.perform("search.addToStash", in: menu)
        #expect(f.queries.opened == [new.url])
        #expect(f.stashed == [new.url])
        let writer = f.controller.tableView(f.table, pasteboardWriterForRow: 0)
        #expect((writer as? NSURL)?.path == new.url.path)
        try f.perform("search.reveal", in: menu)
        #expect(f.revealed == [new.url])
    }

    @Test func clearCloseAndReopenDiscardLateWorkEvenWithSameText() async throws {
        let f = try Fixture()
        defer { f.close() }
        let old = try f.file("Alpha/Unique.txt")
        let new = try f.file("Beta/Unique.txt")
        let original = try await f.seed("Unique", old)
        let oldMenu = f.controller.menu(for: old)
        try f.replace("")
        #expect(f.table.numberOfRows == 0 && !f.controller.isSearching && f.empty.isHidden)
        try f.replace("   ")
        #expect(f.controller.searchTask == nil)
        try f.replace("Unique")
        try await f.until { f.queries.waits.count == 1 }
        let delayed = try #require(f.controller.searchTask)
        try f.key(53, "\u{1b}")
        #expect(delayed.isCancelled && !f.controller.isSearching)
        f.configure(directory: new.url.deletingLastPathComponent())
        try f.key()
        #expect(f.revealed.isEmpty)
        try await f.until { f.queries.requests.count == 2 }
        let request = f.queries.requests[1]
        guard case let .directory(dir) = request.scope else { Issue.record("未使用新目录"); return }
        #expect(dir == new.url.deletingLastPathComponent() && request.query == "Unique")
        f.queries.streams[1].yield([new])
        try await f.until { f.table.numberOfRows == 1 }
        original.yield([old])
        original.finish()
        f.queries.waits.removeFirst().resume()
        await delayed.value
        try f.perform("search.reveal", in: oldMenu)
        #expect(f.queries.requests.count == 2 && f.controller.isSearching)
        #expect(f.controller.uiTestResultPaths == [new.url.path] && f.revealed.isEmpty)
        try f.key(flags: .command)
        #expect(f.revealed == [new.url])
    }

    @Test func scopeChannelsAndKindCannotReviveOldRows() async throws {
        let f = try Fixture()
        defer { f.close() }
        let old = try f.file("AlphaUnique.txt")
        let contentHit = try f.file("note.txt")
        _ = try await f.seed("AlphaUnique", old)
        try f.replace("insideUnique")
        try await f.until { f.queries.waits.count == 1 }
        let delayed = try #require(f.controller.searchTask)
        try f.choose("kindChanged:", index: 3) // 文稿
        #expect(f.table.numberOfRows == 0)
        try f.choose("scopeChanged:", index: 0)
        try await f.until { f.queries.requests.count == 2 }
        guard case .global = f.queries.requests[1].scope else { Issue.record("未切换全局"); return }
        f.queries.streams[1].yield([try f.file("insideUnique.txt")])
        try await f.until { f.table.numberOfRows == 1 }
        try f.choose("channelChanged:", title: L10n.t("search.contents"))
        #expect(f.table.numberOfRows == 0)
        try await f.until { f.queries.requests.count == 3 }
        #expect(f.queries.requests[2].searchNames && f.queries.requests[2].searchContents)
        try f.choose("hiddenChanged:")
        try await f.until { f.queries.requests.count == 4 }
        #expect(f.queries.requests[3].includeHidden)
        try f.choose("channelChanged:", title: L10n.t("search.names"))
        try f.key()
        #expect(f.revealed.isEmpty)
        try await f.until { f.queries.requests.count == 5 }
        let request = f.queries.requests[4]
        #expect(!request.searchNames && request.searchContents && request.query == "insideUnique")
        #expect(request.includeHidden)
        f.queries.streams[4].yield([contentHit])
        f.queries.streams[4].finish()
        await f.controller.searchTask?.value
        f.queries.waits.removeFirst().resume()
        await delayed.value
        try f.choose("kindChanged:", index: 1) // 文件夹
        #expect(f.table.numberOfRows == 0 && !f.empty.isHidden)
        try f.choose("kindChanged:", index: 0)
        #expect(f.queries.requests.count == 5 && f.empty.isHidden)
        #expect(f.controller.uiTestResultPaths == [contentHit.url.path])
        try f.key()
        #expect(f.revealed == [contentHit.url])
    }

    @Test func markedTextInvalidatesWithoutStealingIMECommands() async throws {
        let f = try Fixture()
        defer { f.close() }
        _ = try await f.seed("AlphaUnique", f.file("AlphaUnique.txt"))
        let editor = try #require(f.field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.setMarkedText("nei", selectedRange: NSRange(location: 3, length: 0),
                             replacementRange: editor.selectedRange())
        try #require(editor.hasMarkedText())
        #expect(f.table.numberOfRows == 0 && f.controller.searchTask == nil)
        for selector in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.moveDown(_:)),
                         #selector(NSResponder.cancelOperation(_:))] {
            #expect(!f.controller.control(f.field, textView: editor, doCommandBy: selector))
        }
        let commandReturn = try f.event(36, "\r", .command)
        #expect(!f.window.performKeyEquivalent(with: commandReturn))
        #expect(f.revealed.isEmpty && editor.hasMarkedText())
        editor.insertText("内", replacementRange: editor.markedRange())
        let stream = try await f.release("内")
        let hit = try f.file("内部.txt")
        stream.yield([hit])
        try await f.until { f.table.numberOfRows == 1 }
        #expect(f.queries.requests.map(\.query) == ["AlphaUnique", "内"])
        try f.key()
        #expect(f.revealed == [hit.url])
    }
}
