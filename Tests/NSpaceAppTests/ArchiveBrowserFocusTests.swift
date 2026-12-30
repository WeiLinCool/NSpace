import AppKit
import Testing
@testable import NSpaceApp

/// 只截取 AppKit 开始挂 sheet 时的响应者。宿主不显示，也不依赖哪个测试窗口是 key。
@MainActor
private final class ArchiveFocusWindow: NSWindow {
    weak var captured: NSResponder?
    var archiveName: String?
    var completion: ((NSApplication.ModalResponse) -> Void)?

    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        captured = firstResponder
        archiveName = sheetWindow.title
        completion = handler
    }
}

@MainActor
struct ArchiveBrowserFocusTests {
    // 分栏有独立的目录快照，选中助手按 URL 精确匹配。不能把 /tmp 和 /private/tmp
    // 的两种写法混用，也不能用共享 model 的加载完成代替焦点列已就绪。
    private func snapshotURLs(in pane: PaneViewController) -> [URL] {
        let tab = pane.activeTab
        if tab.viewMode == .columns { return tab.columnVC?.uiTestFocusedColumnItemURLs ?? [] }
        return tab.model.items.map(\.url)
    }

    private func select(_ expected: URL, in pane: PaneViewController, side: Int) throws {
        let mode = pane.activeTab.viewMode
        let snapshot = snapshotURLs(in: pane)
        let target = try #require(snapshot.first { $0.lastPathComponent == expected.lastPathComponent },
                                  "mode=\(mode) side=\(side) expected=\(expected) snapshot=\(snapshot)")
        try #require(target.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path)
        switch mode {
        case .list: pane.activeTab.listVC.uiTestSelect(urls: [target])
        case .icons: pane.activeTab.iconVC?.select(urls: [target])
        case .columns: pane.activeTab.columnVC?.uiTestSelectInFocusedColumn([target])
        }
        try #require(pane.currentSelectedItems().map(\.url) == [target],
                     "mode=\(mode) side=\(side) target=\(target) snapshot=\(snapshot)")
    }

    @Test(arguments: [PaneViewMode.list, .columns, .icons], [false, true])
    func singleClickRenameRequiresContinuousFocus(_ mode: PaneViewMode, manual: Bool) async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-click-rename-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("a.txt")
        let second = root.appendingPathComponent("b.txt")
        try Data().write(to: first)
        try Data().write(to: second)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let grid = PaneGridController(initialDirectory: root)
        window.contentViewController = grid
        // 安装控制器后再定尺寸，让未显示窗口中的图标网格也有可见单元格。
        window.setContentSize(NSSize(width: 720, height: 480))
        let pane = grid.activePane
        defer { pane.suspendPane(); window.close() }
        pane.setViewMode(mode)
        let deadline = ContinuousClock.now + .seconds(5)
        while snapshotURLs(in: pane).count != 2, ContinuousClock.now < deadline {
            try Task.checkCancellation()
            await Task.yield()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        try select(first, in: pane, side: 0)
        let view = try #require(pane.focusTarget as? any SingleClickRenameView)
        try #require(window.makeFirstResponder(view))
        let url = try #require(pane.currentSelectedItems().first?.url)
        let content: any FilePaneContent = switch mode {
        case .list: pane.activeTab.listVC
        case .icons: try #require(pane.activeTab.iconVC)
        case .columns: try #require(pane.activeTab.columnVC)
        }

        if manual {
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let pending = try #require(view.pendingRename.schedule(url, in: view))
            content.renameSelection()
            try #require(content.isEditingName)
            let responder = window.firstResponder
            await pending.value
            #expect(pending.isCancelled)
            #expect(content.isEditingName)
            #expect(window.firstResponder === responder)
            return
        }

        let changed = try #require(view.pendingRename.schedule(url, in: view))
        try select(second, in: pane, side: 0)
        try select(first, in: pane, side: 0)
        await changed.value
        #expect(changed.isCancelled)
        #expect(!content.isEditingName)

        let blurred = try #require(view.pendingRename.schedule(url, in: view))
        let editor = NSTextView(frame: .zero)
        pane.view.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        try #require(window.makeFirstResponder(view))
        editor.removeFromSuperview()
        await blurred.value
        #expect(blurred.isCancelled)

        let covered = try #require(view.pendingRename.schedule(url, in: view))
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: window)
        await covered.value
        #expect(covered.isCancelled)
        #expect(!content.isEditingName)
        #expect(window.firstResponder === view)

        let inactive = try #require(view.pendingRename.schedule(url, in: view))
        let activeProvider = pane.isPaneActiveProvider
        pane.isPaneActiveProvider = { false }
        await inactive.value
        #expect(!content.isEditingName)
        pane.isPaneActiveProvider = activeProvider

        // 等真实双击间隔的任务完成，不用猜测回调何时到达。
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let normal = try #require(view.pendingRename.schedule(url, in: view))
        await normal.value
        #expect(!normal.isCancelled)
        #expect(content.isEditingName)
        let responder = window.firstResponder
        view.pendingRename.cancel()
        #expect(content.isEditingName)
        #expect(window.firstResponder === responder)
    }

    @Test(arguments: [0, 1])
    func iconNameFieldEditorDoesNotCaptureArchiveFocus(sourceSide: Int) async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-archive-label-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("demo.zip")
        let other = root.appendingPathComponent("bravo.txt")
        try (Data([80, 75, 5, 6]) + Data(repeating: 0, count: 18)).write(to: archive)
        try Data().write(to: other)
        let window = ArchiveFocusWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 480),
                                        styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let grid = PaneGridController(initialDirectory: root)
        window.contentViewController = grid
        window.setContentSize(NSSize(width: 1000, height: 480))
        grid.apply(layout: .dualH)
        let panes = grid.visiblePanes
        defer { panes.forEach { $0.suspendPane() }; window.close() }
        let source = panes[sourceSide], previous = panes[1 - sourceSide]
        panes.forEach { $0.setViewMode(.icons) }
        let deadline = ContinuousClock.now + .seconds(5)
        while panes.contains(where: { snapshotURLs(in: $0).count != 2 }), ContinuousClock.now < deadline {
            try Task.checkCancellation()
            await Task.yield()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        try select(archive, in: source, side: sourceSide)
        try select(other, in: previous, side: 1 - sourceSide)
        grid.setActivePane(1 - sourceSide)
        window.displayIfNeeded()
        let collection = try #require(previous.focusTarget as? IconGridCollectionView)
        let path = try #require(collection.selectionIndexPaths.first)
        let item = try #require(collection.item(at: path) as? FileIconItem)
        let label = try #require(item.textField)
        let center = NSPoint(x: label.bounds.midX, y: label.bounds.midY)
        try #require(item.isPointInLabel(label.convert(center, to: collection), in: collection))
        try #require(label.hitTest(label.convert(center, to: label.superview)) === label)
        try #require(label.stringValue == "bravo.txt" && label.isSelectable && !label.isEditable)
        try #require(window.makeFirstResponder(collection))
        label.selectText(nil)
        let editor = try #require(label.currentEditor() as? NSTextView)
        try #require(editor.isFieldEditor && window.firstResponder === editor)
        try #require(editor.delegate === label && !editor.isEditable)
        source.onRequestFocus?()
        let owner = try #require(source.activeTab.iconVC)
        let menu = FileContextMenuBuilder.menu(selection: source.currentSelectedItems(), directory: root, target: owner)
        let index = try #require(menu.items.firstIndex { $0.title == L10n.t("menu.browseArchive") })
        try #require(menu.items[index].isEnabled)

        // 每次都要求菜单真正进入 beginSheet，并核对那一刻和返回后的响应者身份。
        func openArchive(from old: NSTextView, expecting target: NSResponder) throws {
            source.onRequestFocus?()
            try #require(window.firstResponder === old)
            window.captured = nil
            window.archiveName = nil
            menu.performActionForItem(at: index)
            #expect(window.captured === target)
            #expect(window.archiveName == "demo.zip")
            window.completion?(.cancel)
            window.completion = nil
            #expect(window.firstResponder === target)
            #expect(grid.activePane === source)
            #expect(source.currentSelectedItems().map(\.name) == ["demo.zip"])
            #expect(previous.currentSelectedItems().map(\.name) == ["bravo.txt"])
        }
        try openArchive(from: editor, expecting: source.focusTarget)
        #expect(label.currentEditor() == nil)

        // 同为可选、不可编辑的文本，普通标签仍保留文字选区。
        grid.setActivePane(1 - sourceSide)
        let note = NSTextField(wrappingLabelWithString: "Selected text")
        note.sizeToFit()
        previous.view.addSubview(note)
        note.selectText(nil)
        let noteEditor = try #require(note.currentEditor() as? NSTextView)
        try #require(noteEditor.isFieldEditor && !noteEditor.isEditable)
        let selected = noteEditor.selectedRange()
        try #require(selected.length > 0)
        try openArchive(from: noteEditor, expecting: noteEditor)
        #expect(noteEditor.selectedRange() == selected)
        try #require(window.makeFirstResponder(collection))
        note.removeFromSuperview()

        // 真实重命名框也可能复用刚才的窗口 field editor，不能按旧身份误判。
        let previousController = try #require(previous.activeTab.iconVC)
        previousController.renameSelection()
        let renameEditor = try #require(item.renameField.currentEditor() as? NSTextView)
        try #require(renameEditor.isFieldEditor && renameEditor.isEditable)
        try openArchive(from: renameEditor, expecting: renameEditor)
        #expect(previousController.isEditingName)
        #expect(item.renameField.currentEditor() === renameEditor)
    }

    @Test func archiveActionAlignsKeyboardWithTheClickedPane() async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-archive-focus-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("demo.zip")
        let other = root.appendingPathComponent("other.txt")
        try (Data([80, 75, 5, 6]) + Data(repeating: 0, count: 18)).write(to: archive)
        try Data().write(to: other)
        let window = ArchiveFocusWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 480),
                                        styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let grid = PaneGridController(initialDirectory: root)
        window.contentViewController = grid
        grid.apply(layout: .dualH)
        let panes = grid.visiblePanes
        defer {
            panes.forEach { $0.suspendPane() }
            window.close()
        }
        for mode in [PaneViewMode.list, .icons, .columns] {
            panes.forEach { $0.setViewMode(mode) }
            window.contentView?.layoutSubtreeIfNeeded()
            let names = Set([archive.lastPathComponent, other.lastPathComponent])
            let deadline = ContinuousClock.now + .seconds(5)
            for (index, pane) in panes.enumerated() {
                while Set(snapshotURLs(in: pane).map(\.lastPathComponent)) != names,
                      ContinuousClock.now < deadline {
                    try Task.checkCancellation()
                    await Task.yield()
                }
                let snapshot = snapshotURLs(in: pane)
                try #require(Set(snapshot.map(\.lastPathComponent)) == names,
                             "mode=\(mode) pane=\(index) root=\(root) snapshot=\(snapshot) loading=\(pane.activeTab.model.isLoading)")
                try #require(pane.focusTarget.window === window, "mode=\(mode) pane=\(index) 未挂载")
            }
            for side in [0, 1] {
                let source = panes[side], previous = panes[1 - side]
                try select(archive, in: source, side: side)
                try select(other, in: previous, side: 1 - side)
                grid.setActivePane(1 - side)
                try #require(window.makeFirstResponder(previous.focusTarget))
                let oldView = try #require(previous.focusTarget as? any SingleClickRenameView)
                let oldURL = try #require(previous.currentSelectedItems().first?.url)
                let delayed = try #require(oldView.pendingRename.schedule(oldURL, in: oldView))
                source.onRequestFocus?() // 右击时只更新活动窗格
                #expect(delayed.isCancelled, "mode=\(mode) side=\(side) 右击切换活动窗格应立即撤销旧侧的待重命名")
                let owner: NSViewController = switch mode {
                case .list: source.activeTab.listVC
                case .icons: try #require(source.activeTab.iconVC)
                case .columns: try #require(source.activeTab.columnVC)
                }
                let selection = source.currentSelectedItems()
                let menu = FileContextMenuBuilder.menu(selection: selection, directory: root, target: owner)
                let title = L10n.t("menu.browseArchive")
                let index = try #require(menu.items.firstIndex { $0.title == title },
                    """
                    mode=\(mode) side=\(side) selection=\(selection) canBrowse=\(ArchiveBrowserController.canBrowse(selection))
                    mounted=\(owner.viewIfLoaded?.window === window) sheet=\(window.attachedSheet != nil)
                    title=\(title) menu=\(menu.items.map(\.title))
                    """)
                try #require(menu.items[index].isEnabled)
                #expect(grid.activePane === source)
                #expect(window.firstResponder === previous.focusTarget) // 仅构建或放弃菜单不抢焦点
                window.captured = nil
                window.archiveName = nil
                menu.performActionForItem(at: index)
                #expect(window.captured === source.focusTarget)
                #expect(window.firstResponder === source.focusTarget)
                #expect(window.archiveName == archive.lastPathComponent)
                #expect(source.currentSelectedItems().map(\.name) == ["demo.zip"])
                #expect(previous.currentSelectedItems().map(\.name) == ["other.txt"])
                grid.setActivePane(1 - side)
                window.completion?(.cancel)
                window.completion = nil
                await delayed.value
                #expect(window.firstResponder === previous.focusTarget)
                #expect(previous.currentSelectedItems().map(\.url) == [oldURL])

                // Tab 切换后走键盘命令的归档入口；旧侧仍有选中也不能重新进入编辑。
                let keyboard = try #require(oldView.pendingRename.schedule(oldURL, in: oldView))
                grid.cycleFocus(backward: side == 0)
                try #require(grid.activePane === source)
                window.captured = nil
                window.archiveName = nil
                ArchiveBrowserController.present(selection: grid.activePane.currentSelectedItems(), in: window)
                #expect(window.captured === source.focusTarget)
                #expect(window.archiveName == archive.lastPathComponent)
                window.completion?(.cancel)
                window.completion = nil
                await keyboard.value
                #expect(keyboard.isCancelled)
                #expect(window.firstResponder === source.focusTarget)
                #expect(source.currentSelectedItems().map(\.name) == ["demo.zip"])
                #expect(previous.currentSelectedItems().map(\.url) == [oldURL])

                if mode == .list {
                    // 选区已变化且已有文本编辑时，旧命令仍浏览右击的文件，不回写选区或结束编辑。
                    try select(other, in: source, side: side)
                    let editor = NSTextView(frame: .zero)
                    source.view.addSubview(editor)
                    defer { editor.removeFromSuperview() }
                    try #require(window.makeFirstResponder(editor))
                    source.onRequestFocus?()
                    window.archiveName = nil
                    menu.performActionForItem(at: index)
                    #expect(window.archiveName == "demo.zip")
                    #expect(window.captured === editor)
                    #expect(source.currentSelectedItems().map(\.name) == ["other.txt"])
                    window.completion?(.cancel)
                    window.completion = nil
                }
            }
        }
    }
}
