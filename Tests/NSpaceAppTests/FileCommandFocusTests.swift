import AppKit
import Darwin
import Testing
@testable import NSpaceApp

/// 保留生产菜单、目标和 AppKit 派发，只替换实际写剪贴板的 action。
@MainActor
private final class CommandCapture {
    var files: [URL] = []
    var resolvedFiles: [URL] { files.map { $0.resolvingSymlinksInPath() } }
    weak var responder: NSResponder?
}

private extension NSViewController {
    @objc func nspaceCaptureFileCommand(_ sender: NSMenuItem) {
        guard let capture = sender.representedObject as? CommandCapture,
              let owner = self as? any FilePaneContent else { return }
        capture.files = owner.selectedURLs
        capture.responder = view.window?.firstResponder
    }
}

@MainActor
struct FileCommandFocusTests {
    private func snapshotURLs(in pane: PaneViewController) -> [URL] {
        let tab = pane.activeTab
        return tab.viewMode == .columns ? tab.columnVC?.uiTestFocusedColumnItemURLs ?? [] : tab.model.items.map(\.url)
    }

    // /var 与 /private/var 可指向同一夹具。用完整物理路径及设备、inode 确认身份，
    // 再把视图快照的原始 URL 交回视图，尤其是按 URL 精确匹配的分栏。
    private func snapshotURL(for fixture: URL, in pane: PaneViewController) throws -> URL {
        let urls = snapshotURLs(in: pane)
        let path = fixture.resolvingSymlinksInPath().path
        let target = try #require(urls.first { $0.resolvingSymlinksInPath().path == path },
                                  "mode=\(pane.activeTab.viewMode) expected=\(fixture) snapshot=\(urls)")
        var original = stat(), actual = stat()
        try #require(lstat(fixture.path, &original) == 0)
        try #require(lstat(target.path, &actual) == 0)
        try #require(original.st_dev == actual.st_dev && original.st_ino == actual.st_ino)
        return target
    }

    private func selection(in pane: PaneViewController) -> [URL] {
        pane.currentSelectedItems().map { $0.url.resolvingSymlinksInPath() }
    }

    private func withPanes(_ left: PaneViewMode, _ right: PaneViewMode,
                           perform: (NSWindow, PaneGridController, URL, URL) throws -> Void) async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-command-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let alpha = root.appendingPathComponent("alpha.txt")
        let bravo = root.appendingPathComponent("bravo.txt")
        try Data([1]).write(to: alpha)
        try Data([2]).write(to: bravo)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 480),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let grid = PaneGridController(initialDirectory: root)
        window.contentViewController = grid
        window.setContentSize(NSSize(width: 1100, height: 480))
        grid.apply(layout: .dualH)
        let panes = grid.visiblePanes
        defer {
            #expect(!window.isVisible)
            panes.forEach { $0.suspendPane() }
            window.close()
        }
        for (pane, mode) in zip(panes, [left, right]) {
            pane.setViewMode(mode)
            let deadline = ContinuousClock.now + .seconds(5)
            while snapshotURLs(in: pane).count != 2, ContinuousClock.now < deadline {
                try Task.checkCancellation()
                await Task.yield()
            }
            try #require(snapshotURLs(in: pane).count == 2)
            let first = try snapshotURL(for: alpha, in: pane)
            switch mode {
            case .list: pane.activeTab.listVC.uiTestSelect(urls: [first])
            case .icons: pane.activeTab.iconVC?.select(urls: [first])
            case .columns: pane.activeTab.columnVC?.uiTestSelectInFocusedColumn([first])
            }
            try #require(selection(in: pane) == [alpha.resolvingSymlinksInPath()])
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        grid.setActivePane(0)
        try #require(window.makeFirstResponder(panes[0].focusTarget))
        try perform(window, grid, alpha.resolvingSymlinksInPath(), bravo.resolvingSymlinksInPath())
    }

    /// 真实三视图 menu(for:) 负责激活窗格和选择右击行，不弹出菜单、不发送系统事件。
    private func contextMenu(in pane: PaneViewController, for fixture: URL) throws -> (NSMenu, Int, CommandCapture) {
        let url = try snapshotURL(for: fixture, in: pane)
        let view = pane.focusTarget
        let rect: NSRect
        if let table = view as? FocusReportingTableView {
            let row = try #require(table.rowForURLProvider?(url))
            rect = table.rect(ofRow: row)
        } else {
            let icons = try #require(view as? IconGridCollectionView)
            let index = try #require(icons.indexPathForURLProvider?(url))
            rect = try #require(icons.collectionViewLayout?.layoutAttributesForItem(at: index)?.frame)
        }
        let point = view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                    timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                                                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try #require(view.menu(for: event))
        menu.autoenablesItems = false
        let index = try #require(menu.items.firstIndex { $0.action == #selector(FileListViewController.copyPath(_:)) })
        let item = menu.items[index]
        try #require((item.target as? NSViewController)?.parent === pane)
        let capture = CommandCapture()
        item.action = #selector(NSViewController.nspaceCaptureFileCommand(_:))
        item.representedObject = capture
        return (menu, index, capture)
    }

    /// 只检查响应链上会收到各命令的对象，不执行副本、简介、复制或删除。
    private func recipient(_ action: Selector, in window: NSWindow) -> NSResponder? {
        var responder = window.firstResponder
        while let current = responder {
            if current.responds(to: action) { return current }
            responder = current.nextResponder
        }
        return nil
    }

    @Test(arguments: [PaneViewMode.list, .icons, .columns], [PaneViewMode.list, .icons, .columns])
    func menuCommandMovesKeyboardToItsPane(left: PaneViewMode, right: PaneViewMode) async throws {
        try await withPanes(left, right) { window, grid, alpha, bravo in
            // 方向键恢复 alpha 选区后，从刚获焦的一侧反向验证同一组命令。
            for side in [1, 0] {
                let old = grid.visiblePanes[1 - side], clicked = grid.visiblePanes[side]
                let icons = clicked.activeTab.viewMode == .icons
                let (menu, index, capture) = try contextMenu(in: clicked, for: bravo)
                try #require(grid.activePane === clicked && window.firstResponder === old.focusTarget)
                try #require(selection(in: clicked) == [bravo])
                menu.performActionForItem(at: index)
                #expect(capture.resolvedFiles == [bravo])
                #expect(capture.responder === clicked.focusTarget)
                #expect(window.firstResponder === clicked.focusTarget)
                #expect(grid.activePane === clicked)
                #expect(selection(in: old) == [alpha])
                #expect(selection(in: clicked) == [bravo])
                for action in [#selector(FileListViewController.duplicateItems(_:)), #selector(FileListViewController.getInfo(_:)),
                               #selector(NSText.copy(_:)), #selector(NSText.cut(_:)), #selector(FileListViewController.moveToTrash(_:)),
                               #selector(FileListViewController.deleteImmediately(_:))] {
                    let target = recipient(action, in: window)
                    let matches = target === menu.items[index].target
                    #expect(matches, "\(action) → \(String(describing: target))")
                }
                // 图标视图的两个单元格左右排列，表格与分栏上下排列。
                let arrow = icons ? "\u{F702}" : "\u{F700}"
                let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                                                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                        characters: arrow, charactersIgnoringModifiers: arrow,
                                                        isARepeat: false, keyCode: icons ? 123 : 126))
                window.firstResponder?.keyDown(with: key)
                #expect(selection(in: clicked) == [alpha])
                #expect(selection(in: old) == [alpha])
            }
        }
    }

    @Test func reverseDirectionRetainsMultiSelectionAndLeavesReadOnlyIconLabel() async throws {
        try await withPanes(.list, .icons) { window, grid, alpha, bravo in
            let clicked = grid.visiblePanes[0], old = grid.visiblePanes[1]
            let targets = try [alpha, bravo].map { try snapshotURL(for: $0, in: clicked) }
            clicked.activeTab.listVC.uiTestSelect(urls: targets)
            try #require(Set(selection(in: clicked)) == [alpha, bravo])
            grid.setActivePane(1)
            let icons = try #require(old.focusTarget as? IconGridCollectionView)
            let indexPath = try #require(icons.selectionIndexPaths.first)
            let label = try #require(icons.item(at: indexPath)?.textField)
            label.selectText(nil)
            let editor = try #require(label.currentEditor())
            try #require(FileIconItem.isReadOnlyNameEditor(editor))
            let (menu, index, capture) = try contextMenu(in: clicked, for: bravo)
            #expect(window.firstResponder === editor)
            menu.performActionForItem(at: index)
            #expect(window.firstResponder === clicked.focusTarget && grid.activePane === clicked)
            #expect(Set(capture.resolvedFiles) == [alpha, bravo])
            #expect(Set(selection(in: clicked)) == [alpha, bravo])
            #expect(selection(in: old) == [alpha])
        }
    }

    @Test func constructingOrDispatchingAStaleMenuDoesNotTakeFocus() async throws {
        try await withPanes(.list, .icons) { window, grid, _, bravo in
            let old = grid.visiblePanes[0], clicked = grid.visiblePanes[1]
            let (menu, index, capture) = try contextMenu(in: clicked, for: bravo)
            #expect(window.firstResponder === old.focusTarget)
            #expect(grid.activePane === clicked && capture.files.isEmpty)
            cancelMenu(NSMenu()) // 同一进程内其他菜单的结束不能引发移焦。
            #expect(window.firstResponder === old.focusTarget)
            grid.setActivePane(0)
            menu.performActionForItem(at: index)
            #expect(window.firstResponder === old.focusTarget && grid.activePane === old)
        }
    }

    /// 无窗口菜单宿主只重放 AppKit 跟踪边界。仅对尚未打开的 NSMenu 调用 cancelTracking
    /// 不会产生 didEndTracking，不能覆盖 Esc。后续按键、选区与行内编辑都走真实响应链。
    private func cancelMenu(_ menu: NSMenu) {
        let center = NotificationCenter.default
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
    }

    @Test(arguments: [PaneViewMode.list, .icons, .columns])
    func returnAfterCancellationEditsTheClickedFile(_ mode: PaneViewMode) async throws {
        try await withPanes(mode == .icons ? .columns : .icons, mode) { window, grid, alpha, bravo in
            let old = grid.visiblePanes[0], clicked = grid.visiblePanes[1]
            let (menu, _, capture) = try contextMenu(in: clicked, for: bravo)
            try #require(window.firstResponder === old.focusTarget && grid.activePane === clicked)
            cancelMenu(menu)
            #expect(capture.files.isEmpty)
            // 自测不可因宿主使用「回车打开」而启动外部应用。
            try #require(Preferences.enterAction == "rename")
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                    characters: "\r", charactersIgnoringModifiers: "\r",
                                                    isARepeat: false, keyCode: 36))
            window.firstResponder?.keyDown(with: key)
            let editor = try #require(window.firstResponder as? NSTextView)
            let field = try #require((editor.delegate as AnyObject?) as? InlineRenameField)
            #expect(editor.string == bravo.lastPathComponent)
            #expect(field.isDescendant(of: clicked.view))
            #expect(!field.isDescendant(of: old.view))
            var submitted = ""
            field.onCommit = { name, _ in submitted = name }
            editor.insertText("cross.txt", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            _ = field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            #expect(submitted == "cross.txt")
            #expect(grid.activePane === clicked)
            #expect(selection(in: old) == [alpha])
            #expect(try Data(contentsOf: alpha) == Data([1]))
            #expect(try Data(contentsOf: bravo) == Data([2]))
        }
    }

    @Test func arrowsAfterCancellationOnlyMoveTheClickedSelection() async throws {
        try await withPanes(.list, .list) { window, grid, alpha, bravo in
            let old = grid.visiblePanes[0], clicked = grid.visiblePanes[1]
            let (menu, _, _) = try contextMenu(in: clicked, for: bravo)
            cancelMenu(menu)
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                                                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                    characters: "\u{F700}", charactersIgnoringModifiers: "\u{F700}",
                                                    isARepeat: false, keyCode: 126))
            window.firstResponder?.keyDown(with: key)
            #expect(grid.activePane === clicked && window.firstResponder === clicked.focusTarget)
            #expect(selection(in: clicked) == [alpha])
            #expect(selection(in: old) == [alpha])
        }
    }

    enum Editing: CaseIterable, Sendable { case path, rename, text }

    @Test(arguments: Editing.allCases, [true, false])
    func menuCommandProtectsEditors(_ editing: Editing, cancel: Bool) async throws {
        try await withPanes(.list, .list) { window, grid, _, bravo in
            let old = grid.visiblePanes[0], clicked = grid.visiblePanes[1]
            switch editing {
            case .path: old.editPath(nil)
            case .rename: old.activeTab.listVC.renameSelection()
            case .text:
                let text = NSTextView(frame: .zero)
                old.view.addSubview(text)
                try #require(window.makeFirstResponder(text))
            }
            let editor = try #require(window.firstResponder as? NSText)
            let (menu, index, capture) = try contextMenu(in: clicked, for: bravo)
            if cancel { cancelMenu(menu) } else { menu.performActionForItem(at: index) }
            #expect(capture.resolvedFiles == (cancel ? [] : [bravo]))
            #expect(window.firstResponder === editor)
            if editing == .path { #expect(old.uiTestPathEditorHasFocus) }
            if editing == .rename { #expect(old.activeTab.listVC.isEditingName) }
        }
    }
}
