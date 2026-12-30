import AppKit
import FolderSyncEngine

/// 预览和确认共用一张表。行号只用于定位当前视图，勾选和方向始终按相对路径保存。
@MainActor
final class FolderSyncTable: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private var rows: [FolderSyncEntry] = []
    private var editable = false
    private var review: FolderSyncSelection.Review?
    var selection = FolderSyncSelection()
    var onSelectionChange: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let columns: [(String, String, CGFloat)] = [
            ("check", "", 32), ("path", "folderSync.path", 200),
            ("status", "folderSync.status", 112), ("left", "folderSync.left", 164),
            ("right", "folderSync.right", 164), ("direction", "folderSync.direction", 152)
        ]
        for (id, key, width) in columns {
            let column = NSTableColumn(identifier: .init(id))
            column.title = key.isEmpty ? "" : L10n.t(key)
            column.minWidth = id == "path" ? 120 : width
            column.width = width
            column.resizingMask = id == "path" ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
            table.addTableColumn(column)
        }
        table.style = .plain
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.delegate = self
        table.dataSource = self
        documentView = table
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        borderType = .bezelBorder
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func display(_ entries: [FolderSyncEntry], editable: Bool, review: FolderSyncSelection.Review? = nil) {
        rows = entries
        self.editable = editable
        self.review = review
        table.deselectAll(nil)
        table.reloadData()
        if !rows.isEmpty { table.scrollRowToVisible(0) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, rows.indices.contains(row) else { return nil }
        let entry = rows[row]
        let direction = review?.directions[entry.id] ?? selection.directions[entry.id]
        switch id.rawValue {
        case "check":
            guard entry.canSync(.leftToRight) || entry.canSync(.rightToLeft) else { return nil }
            let box = table.makeView(withIdentifier: id, owner: self) as? NSButton
                ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle(_:)))
            box.identifier = id
            box.setAccessibilityLabel(entry.relativePath)
            box.state = selection.isChecked(entry) ? .on : .off
            box.isEnabled = editable
            return box
        case "path":
            return label(id, entry.relativePath, middle: true)
        case "left", "right":
            let item = id.rawValue == "left" ? entry.left : entry.right
            return label(id, metadata(item), color: .secondaryLabelColor, numeric: true)
        case "status":
            if entry.isSyncArtifact {
                return label(id, SyncText.get("sync.recoveryItem"), color: .systemOrange)
            }
            let key: String = switch entry.difference {
            case .leftOnly: "folderSync.leftOnly"
            case .rightOnly: "folderSync.rightOnly"
            case .different: editable ? "folderSync.different" : "conflict.replace"
            case .identical: "folderSync.identical"
            case .typeConflict: "folderSync.typeConflict"
            case .unsupported: entry.ambiguousName ? "folderSync.error.ambiguousName" : "folderSync.unsupported"
            }
            let warning = [.different, .typeConflict, .unsupported].contains(entry.difference)
            return label(id, L10n.t(key), color: warning ? .systemOrange : .secondaryLabelColor)
        default:
            if editable && entry.difference == .different {
                return directionMenu(entry)
            }
            let text: String
            if entry.difference == .leftOnly || direction == .leftToRight {
                text = L10n.t("folderSync.toRight")
            } else if entry.difference == .rightOnly || direction == .rightToLeft {
                text = L10n.t("folderSync.toLeft")
            } else {
                text = L10n.t("conflict.skip")
            }
            let field = label(id, text, color: direction == nil ? .secondaryLabelColor : .labelColor)
            if let route = review?.route(for: entry.id) {
                field.toolTip = L10n.t("conflict.source") + " · " + route.source
                    + "\n" + L10n.t("conflict.existing") + " · " + route.target
                field.setAccessibilityHelp(field.toolTip)
            }
            return field
        }
    }

    private func metadata(_ item: FolderSyncItem?) -> String {
        guard let item else { return "" }
        let info: String = switch item.kind {
        case .directory: L10n.t("kind.folder")
        case .file: Formatters.size.string(fromByteCount: item.size)
        case .symlink: L10n.t("folderSync.link")
        case .other: L10n.t("folderSync.unsupported")
        }
        return info + " · " + Formatters.relativeDate(item.modified)
    }

    private func label(_ id: NSUserInterfaceItemIdentifier, _ text: String,
                       color: NSColor = .labelColor, middle: Bool = false, numeric: Bool = false) -> NSTextField {
        let field = table.makeView(withIdentifier: id, owner: self) as? NSTextField
            ?? NSTextField(labelWithString: "")
        field.identifier = id
        field.font = numeric ? .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                             : .systemFont(ofSize: Formatters.listFontSize)
        field.lineBreakMode = middle ? .byTruncatingMiddle : .byTruncatingTail
        field.textColor = color
        field.stringValue = text
        field.toolTip = text
        field.setAccessibilityHelp(nil)
        return field
    }

    private func directionMenu(_ entry: FolderSyncEntry) -> NSPopUpButton {
        let id = NSUserInterfaceItemIdentifier("chooseDirection")
        let menu: NSPopUpButton
        if let existing = table.makeView(withIdentifier: id, owner: self) as? NSPopUpButton {
            menu = existing
        } else {
            menu = NSPopUpButton()
            menu.identifier = id
            menu.controlSize = .small
            menu.addItems(withTitles: [L10n.t("folderSync.chooseDirection"),
                                       L10n.t("folderSync.toRight"), L10n.t("folderSync.toLeft")])
            menu.target = self
            menu.action = #selector(chooseDirection(_:))
        }
        menu.setAccessibilityLabel(L10n.t("folderSync.direction") + " " + entry.relativePath)
        let direction = selection.directions[entry.id]
        menu.selectItem(at: direction == .leftToRight ? 1 : direction == .rightToLeft ? 2 : 0)
        return menu
    }

    @objc private func toggle(_ sender: NSButton) {
        let row = table.row(for: sender)
        guard editable, rows.indices.contains(row) else { return }
        selection.check(rows[row], sender.state == .on)
        changed(row)
    }

    @objc private func chooseDirection(_ sender: NSPopUpButton) {
        let row = table.row(for: sender)
        guard editable, rows.indices.contains(row) else { return }
        switch sender.indexOfSelectedItem {
        case 1: selection.choose(.leftToRight, for: rows[row])
        case 2: selection.choose(.rightToLeft, for: rows[row])
        default: selection.check(rows[row], false)
        }
        changed(row)
    }

    private func changed(_ row: Int) {
        table.reloadData(forRowIndexes: IndexSet(integer: row),
                         columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        onSelectionChange?()
    }
}
