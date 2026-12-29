import AppKit
import Testing
@testable import NSpaceApp

@MainActor
private final class ListRows: NSObject, NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int { 77 }
}

@MainActor
@Test func fileListTracksPaneWidthAndKeepsRowsAboveScroller() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 1162),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let model = DirectoryViewModel(directory: URL(fileURLWithPath: #filePath).deletingLastPathComponent())
    defer { model.suspend() }
    let list = FileListViewController(model: model)
    window.contentViewController = list
    let table = list.tableView
    let scroll = try #require(table.enclosingScrollView as? BlankAreaScrollView)
    let clip = scroll.contentView
    let name = try #require(table.tableColumn(withIdentifier: .init("name")))
    let rows = ListRows()
    defer { withExtendedLifetime(rows) {} }
    table.dataSource = rows
    table.reloadData()
    table.selectRowIndexes([75], byExtendingSelection: false)

    func resize(_ width: CGFloat) {
        window.setContentSize(NSSize(width: width, height: 1162))
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    // 单栏保存过的宽度不应在左右分栏时挤掉日期、大小和种类。
    let stored = Preferences.columnWidths
    for style in [NSScroller.Style.overlay, .legacy] {
        scroll.scrollerStyle = style
        scroll.resetColumnFit(preferredNameWidth: 1567)
        for width: CGFloat in [1855, 1000, 846, 320, 1000] {
            resize(width)
            let bar = try #require(scroll.horizontalScroller)
            let viewport = clip.bounds.width - clip.contentInsets.left - clip.contentInsets.right
            let last = try #require(table.tableColumns.indices.last)
            let edge = table.rect(ofColumn: last).maxX
            if width == 320 {
                #expect(!bar.isHidden)
                #expect(name.width == name.minWidth)
                #expect(edge > viewport)
                let track = scroll.convert(bar.bounds, from: bar)
                #expect(abs(track.maxY - scroll.bounds.maxY) < 1)
                #expect(clip.frame.maxY <= track.minY)
                let end = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: edge, y: table.bounds.maxY),
                                                         size: clip.bounds.size))
                #expect(end.minX > 0)
                #expect(end.maxY - table.rect(ofRow: 76).maxY >= FileListViewController.blankTailHeight)
                clip.scroll(to: end.origin)
                scroll.reflectScrolledClipView(clip)
            } else {
                #expect(bar.isHidden)
                #expect(abs(edge - viewport) <= 1)
                #expect(clip.bounds.minX == 0)
                #expect(clip.frame.maxY == scroll.bounds.maxY)
            }
            #expect(table.selectedRow == 75)
            #expect(list.uiTestBottomInset == FileListViewController.blankTailHeight)
        }
    }
    // 用户偏好的较短列宽先保留，临时变窄后可以再次恢复。
    scroll.resetColumnFit(preferredNameWidth: 360)
    resize(1000)
    #expect(name.width == 360)
    resize(500)
    #expect(name.width < 360)
    resize(1000)
    #expect(name.width == 360)
    #expect(Preferences.columnWidths == stored)
    #expect(list.uiTestBlankAreaMenu() != nil)
}
