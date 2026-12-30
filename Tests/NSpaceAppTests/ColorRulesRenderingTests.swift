import AppKit
import ColorRulesEngine
import Testing
@testable import NSpaceApp

@MainActor
struct ColorRulesRenderingTests {
    private func mark(in view: NSView) -> FileColor? {
        let marks = view.subviews.compactMap { $0 as? FileColorMark }
        #expect(marks.count <= 1)
        return marks.first(where: { !$0.isHidden })?.color
    }

    @Test func refreshDuringDeferredRenameUsesDisplayedFiles() async throws {
        let root = URL.temporaryDirectory.appending(path: "nspace-uitest-color-view-\(UUID())",
                                                    directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func url(_ name: String) -> URL { root.appending(path: name, directoryHint: .notDirectory) }
        let initial = ["1.txt", "2.csv", "3.txt"]
        for name in initial { try Data().write(to: url(name)) }

        // 不显示窗口。暂停文件监听，显式重读，让增删顺序不受 FSEvents 合并时机影响。
        let model = DirectoryViewModel(directory: root)
        let list = FileListViewController(model: model)
        let grid = FileIconGridViewController(model: model)
        let owner = FileColumnViewController(model: model)
        let column = ColumnUnit(directory: root, owner: owner)
        defer { model.stopWatching(); column.cancelLoad() }
        for view in [list.view, grid.view, column] {
            view.frame = NSRect(x: 0, y: 0, width: view === column ? 220 : 760, height: 400)
            view.layoutSubtreeIfNeeded()
        }
        model.suspend()
        column.reload()
        func waitForSnapshot(_ names: [String]) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while (model.isLoading || column.isLoading), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(!model.isLoading && !column.isLoading)
            try #require(model.items.map(\.name) == names)
            for view in [list.view, grid.view, column] { view.layoutSubtreeIfNeeded() }
        }
        try await waitForSnapshot(initial)
        let collection = try #require(grid.focusTarget as? IconGridCollectionView)
        let selected = model.items[1].url
        list.select(urls: [selected])
        grid.select(urls: [selected])
        column.highlight(url: selected)
        func tableCell(_ table: NSTableView, _ row: Int) throws -> NameCellView {
            let index = table.column(withIdentifier: .init("name"))
            return try #require(table.view(atColumn: index, row: row, makeIfNecessary: true) as? NameCellView)
        }
        func icon(_ row: Int) throws -> FileIconItem {
            try #require(collection.item(at: IndexPath(item: row, section: 0)) as? FileIconItem)
        }
        let listCells = try initial.indices.map { try tableCell(list.tableView, $0) }
        let columnCells = try initial.indices.map { try tableCell(column.tableView, $0) }
        let icons = try initial.indices.map { try icon($0) }
        let rules = try ColorRuleSet(rules: [
            ColorRule(match: .extensions, value: "txt", color: .purple),
            ColorRule(match: .extensions, value: "csv", color: .green)
        ])
        let disabled = try ColorRuleSet(rules: rules.rules, isEnabled: false)
        func check(_ snapshot: ColorRuleSet, _ expected: [FileColor?]) {
            list.refreshColors(snapshot)
            grid.refreshColors(snapshot)
            column.refreshColors(snapshot)
            for cells in [listCells, columnCells] {
                #expect(cells.map { $0.textField?.stringValue } == initial)
                #expect(cells.map { mark(in: $0) } == expected)
            }
            #expect(icons.map { $0.textField?.stringValue } == initial)
            #expect(icons.map { mark(in: $0.view) } == expected)
            #expect(list.selectedURLs == [selected])
            #expect(grid.selectedURLs == [selected])
            #expect(list.row(forURL: selected) == 1)
            #expect(collection.indexPathForURLProvider?(selected) == IndexPath(item: 1, section: 0))
            #expect(column.selectedItems.map(\.url) == [selected])
        }

        list.beginRename(row: 1)
        grid.beginRename(at: IndexPath(item: 1, section: 0))
        owner.beginRename(in: column, row: 1)
        try #require(list.isEditingName && grid.isEditingName && owner.isEditingName)
        let fields = [listCells[1].renameField, icons[1].renameField, columnCells[1].renameField]
        for field in fields { field.stringValue = "draft.csv" }

        try Data().write(to: url("0.csv"))
        model.reload()
        column.reload()
        try await waitForSnapshot(["0.csv"] + initial)
        check(rules, [.purple, .green, .purple])
        try fm.removeItem(at: url("0.csv"))
        try fm.removeItem(at: url("1.txt"))
        model.reload()
        column.reload()
        try await waitForSnapshot(["2.csv", "3.txt"])
        check(disabled, [nil, nil, nil])
        check(rules, [.purple, .green, .purple])
        for field in fields {
            #expect(!field.isHidden && field.stringValue == "draft.csv")
            field.onCancel?()
        }
        #expect(!list.isEditingName && !grid.isEditingName && !owner.isEditingName)
        #expect(list.item(atRow: 0)?.name == "2.csv")
        #expect(column.items.map(\.name) == ["2.csv", "3.txt"])
        #expect(list.selectedURLs == [selected])
        #expect(grid.selectedURLs == [selected])
        grid.view.layoutSubtreeIfNeeded()
        #expect(try icon(0).textField?.stringValue == "2.csv")

        // 应用新快照后再倒序，复用中的格子必须跟随新项，选中仍是同一 URL。
        model.sort = .init(key: .name, ascending: false)
        column.reload()
        try await waitForSnapshot(["3.txt", "2.csv"])
        let firstList = try tableCell(list.tableView, 0)
        let firstColumn = try tableCell(column.tableView, 0)
        let firstIcon = try icon(0)
        list.refreshColors(rules)
        column.refreshColors(rules)
        grid.refreshColors(rules)
        for host in [firstList, firstColumn, firstIcon.view] {
            #expect(mark(in: host) == .purple)
        }
        #expect(firstList.textField?.stringValue == "3.txt")
        #expect(firstColumn.textField?.stringValue == "3.txt")
        #expect(firstIcon.textField?.stringValue == "3.txt")
        #expect(list.selectedURLs == [selected])
        #expect(grid.selectedURLs == [selected])
        #expect(column.selectedItems.map(\.url) == [selected])
    }
}
