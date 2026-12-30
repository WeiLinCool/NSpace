import AppKit
import Testing
@testable import NSpaceApp

/// 不启动 AppDelegate、不展示窗口。用静态表单替代需要读取磁盘权限或用户规则的插件。
@MainActor
@Suite(.serialized)
struct SettingsSearchTests {
    private struct Page: SettingsPage {
        let pageTitleKey = "settings.tab.permissions"
        let query: String

        func makeView() -> NSView {
            let note = NSTextField(wrappingLabelWithString: String(repeating: "Long note 长说明 ", count: 200))
            let stack = NSStackView(views: [
                NSTextField(labelWithString: "A \(query)"),
                NSTextField(labelWithString: "B \(query)"), note,
                NSButton(title: "Last 最后一项", target: nil, action: nil)
            ])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.edgeInsets = .init(top: 16, left: 16, bottom: 16, right: 16)
            let page = NSView()
            stack.translatesAutoresizingMaskIntoConstraints = false
            page.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: page.leadingAnchor),
                stack.topAnchor.constraint(equalTo: page.topAnchor),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: page.trailingAnchor),
            ])
            return page
        }
    }

    @MainActor
    private final class Fixture: NSObject {
        let controller: SettingsWindowController
        let window: NSWindow
        let content: NSView
        let field: NSSearchField
        let table: NSTableView
        let index: [SettingsSearch.Hit]
        let update: NSButton
        let query = L10n.t("settings.checkForUpdates").contains("检查") ? "检查" : "check"
        var updateCalls = 0

        init(size: NSSize) throws {
            _ = NSApplication.shared
            controller = SettingsWindowController(pages: [Page(query: query)])
            window = try #require(controller.window)
            window.setContentSize(size)
            content = try #require(window.contentView)
            content.layoutSubtreeIfNeeded()
            field = try #require(content.subviews.compactMap { $0 as? NSSearchField }.first)
            let documents = content.subviews.compactMap { ($0 as? NSScrollView)?.documentView }
            table = try #require(documents.first as? NSTableView)
            let tabs = try #require(content.subviews.compactMap { $0 as? NSTabView }.first)
            index = SettingsSearch.index(tabs)
            update = try #require(index.first { $0.text == L10n.t("settings.checkForUpdates") }?.view as? NSButton)
            super.init()
            update.target = self
            update.action = #selector(unexpectedUpdate)
            #expect(!window.isVisible)
            #expect(content.bounds.size == size)
        }

        @objc private func unexpectedUpdate() { updateCalls += 1 }

        func search(_ query: String) {
            #expect(window.makeFirstResponder(field))
            guard let editor = field.currentEditor() as? NSTextView else {
                Issue.record("No search field editor")
                return
            }
            editor.selectAll(nil)
            editor.insertText(query, replacementRange: editor.selectedRange())
            content.layoutSubtreeIfNeeded()
        }

        func key(_ code: UInt16, _ characters: String) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: code >= 125 ? [.function, .numericPad] : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event)
            content.layoutSubtreeIfNeeded()
        }

        func expectReachable(_ view: NSView) {
            let rect = content.convert(view.bounds, from: view)
            #expect(content.bounds.contains(rect))
            #expect(view.visibleRect.contains(view.bounds))
            let center = NSPoint(x: rect.midX, y: rect.midY)
            #expect(content.hitTest(content.convert(center, to: content.superview)) === view)
            #expect(window.firstResponder === view)
        }
    }

    @Test func fourResultsLeaveUpdateReachableWithoutInvokingIt() throws {
        let f = try Fixture(size: .init(width: 720, height: 520))
        defer { f.window.close() }
        f.search(f.query)
        #expect(f.table.numberOfRows == 4)
        let matches = SettingsSearch.matches(f.query, in: f.index)
        let row = try #require(matches.firstIndex { $0.view === f.update })
        f.table.selectRowIndexes([row], byExtendingSelection: false)
        #expect(f.table.sendAction(f.table.action, to: f.table.target))
        f.content.layoutSubtreeIfNeeded()
        f.expectReachable(f.update)
        let scroll = try #require(f.update.enclosingScrollView)
        let before = scroll.documentVisibleRect
        let first = try #require(f.index.first?.view)
        first.scrollToVisible(first.bounds)
        #expect(scroll.documentVisibleRect != before)
        f.update.scrollToVisible(f.update.bounds)
        f.expectReachable(f.update)
        f.window.setContentSize(.init(width: 760, height: 560))
        #expect(f.table.sendAction(f.table.action, to: f.table.target))
        f.window.setContentSize(f.window.contentMinSize)
        f.content.layoutSubtreeIfNeeded()
        f.expectReachable(f.update)
        #expect(f.updateCalls == 0)
    }

    @Test func tabArrowReturnFocusesQuickLaunchWithoutRecording() throws {
        let f = try Fixture(size: .init(width: 760, height: 560))
        defer { f.window.close() }
        f.search(L10n.t("menu.quickLaunch").trimmingCharacters(in: CharacterSet(charactersIn: "…")))
        #expect(f.controller.uiTestSelectedTabIndex == 0)
        try f.key(48, "\t")
        try #require(f.window.firstResponder === f.table)
        try f.key(125, "\u{F701}")
        #expect(f.table.selectedRow == 0)
        try f.key(36, "\r")
        #expect(f.controller.uiTestSelectedTabIndex == 1)
        let recorder = try #require(f.window.firstResponder as? ShortcutRecorderButton)
        #expect(recorder.bindingID == "quickLaunch")
        #expect(!recorder.isRecording)
        f.expectReachable(recorder)
        try f.key(53, "\u{1B}")
        #expect(f.field.stringValue.isEmpty)
        #expect(f.window.firstResponder === f.field.currentEditor())
        #expect(f.controller.uiTestSelectedTabIndex == 1)
    }

    @Test func escapeEmptyAndChangedQueriesDiscardOldSelection() throws {
        let f = try Fixture(size: .init(width: 720, height: 520))
        defer { f.window.close() }
        f.search(f.query)
        try f.key(125, "\u{F701}")
        try #require(f.window.firstResponder === f.table)
        try f.key(125, "\u{F701}")
        #expect(f.table.selectedRow == 1)
        try f.key(126, "\u{F700}")
        #expect(f.table.selectedRow == 0)
        try f.key(53, "\u{1B}")
        #expect(f.field.stringValue.isEmpty)
        #expect(f.window.firstResponder === f.field.currentEditor())
        #expect(!f.controller.uiTestSearchResultsVisible)
        f.search("no-such-setting-不存在")
        try f.key(36, "\r")
        #expect(f.table.numberOfRows == 0)
        #expect(f.controller.uiTestSelectedTabIndex == 0)
        #expect(f.window.firstResponder === f.field.currentEditor())
        try f.key(53, "\u{1B}")
        #expect(f.field.stringValue.isEmpty)
        f.search(f.query)
        try f.key(126, "\u{F700}")
        #expect(f.table.selectedRow == 3)
        f.search("Last 最后一项")
        #expect(f.table.selectedRow == -1)
        try f.key(36, "\r")
        #expect(f.controller.uiTestSelectedTabIndex == 2)
        let last = try #require(f.index.first { $0.text == "Last 最后一项" })
        f.expectReachable(last.view)
        #expect(f.updateCalls == 0)
    }

    @Test func scrollsResultsAndSkipsControlsHiddenAfterIndexing() throws {
        let f = try Fixture(size: .init(width: 720, height: 520))
        defer { f.window.close() }
        f.search(L10n.t("settings.tab.shortcuts"))
        try #require(f.table.numberOfRows > 6)
        try f.key(126, "\u{F700}")
        #expect(f.table.selectedRow == f.table.numberOfRows - 1)
        #expect(f.table.visibleRect.contains(f.table.rect(ofRow: f.table.selectedRow)))
        f.update.isHidden = true
        f.search(f.query)
        #expect(f.table.numberOfRows == 3)
        #expect(f.table.visibleRect.contains(f.table.rect(ofRow: 0)))
        f.search("   ")
        #expect(!f.controller.uiTestSearchResultsVisible)
        #expect(f.table.numberOfRows == 0)
    }
}
