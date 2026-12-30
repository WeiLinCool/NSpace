import AppKit
import RemoteLocations

private final class RemoteTable: NSTableView {
    var activate: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            activate?()
        } else { super.keyDown(with: event) }
    }
}

@MainActor
final class RemoteBrowserView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    enum Movement { case visit, back, forward, refresh }
    var onMove: ((RemotePath, Movement) -> Void)?
    var onInvalidPath: (() -> Void)?
    var onDownload: ((RemoteEntry) -> Void)?
    var onUpload: (() -> Void)?
    var onDisconnect: (() -> Void)?

    private let title = NSTextField(labelWithString: "")
    private let address = NSTextField()
    private let back = NSButton()
    private let forward = NSButton()
    private let up = NSButton()
    private let reload = NSButton()
    private let upload = NSButton()
    private let download = NSButton()
    private let disconnect = NSButton()
    private let table = RemoteTable()
    private let empty = NSTextField(labelWithString: L10n.remote("empty"))
    private var previous: [RemotePath] = []
    private var next: [RemotePath] = []
    private(set) var listing: RemoteDirectory?
    var busy = false { didSet { updateButtons() } }
    private var selected: RemoteEntry? { entry(at: table.selectedRow) }

    init() {
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (button, key, action) in [
            (disconnect, "disconnect", #selector(endConnection)),
            (upload, "upload", #selector(chooseFile)),
            (download, "download", #selector(chooseDestination))
        ] {
            button.bezelStyle = .rounded
            button.identifier = .init("remote." + key)
            button.title = L10n.remote(key)
            button.toolTip = button.title
            button.target = self
            button.action = action
        }
        for (button, symbol, key, action) in [
            (back, "chevron.backward", "back", #selector(goBack)),
            (forward, "chevron.forward", "forward", #selector(goForward)),
            (up, "arrow.up", "goUp", #selector(goUp)),
            (reload, "arrow.clockwise", "refresh", #selector(refresh))
        ] {
            let text = L10n.remote(key)
            button.identifier = .init("remote." + key)
            button.image = NSImage.officialSymbol(symbol, fallback: "folder", accessibility: text)
            button.imagePosition = .imageOnly
            button.bezelStyle = .accessoryBarAction
            button.isBordered = false
            button.contentTintColor = .secondaryLabelColor
            button.setAccessibilityLabel(text)
            button.toolTip = text
            button.target = self
            button.action = action
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        address.target = self
        address.action = #selector(enterAddress)
        address.setAccessibilityLabel(L10n.remote("path"))
        address.toolTip = L10n.remote("path")
        address.setContentHuggingPriority(.defaultLow, for: .horizontal)
        address.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [title, disconnect])
        header.spacing = 8
        let bar = NSStackView(views: [back, forward, up, reload, address, upload, download])
        bar.spacing = 8
        let rule = NSBox()
        rule.boxType = .separator

        for (key, width) in [("name", 376), ("size", 108), ("modified", 172)] {
            let column = NSTableColumn(identifier: .init(key))
            column.title = L10n.remote(key)
            column.width = CGFloat(width)
            column.minWidth = 80
            column.resizingMask = key == "name" ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(activateClickedRow)
        table.activate = { [weak self] in self?.activate(self?.selected) }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        empty.identifier = .init("remote.empty")
        empty.textColor = .secondaryLabelColor
        for view in [header, bar, rule, scroll, empty] as [NSView] {
            addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            if view !== empty {
                let inset: CGFloat = view === scroll || view === rule ? 0 : 12
                view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset).isActive = true
                view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset).isActive = true
            }
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            rule.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            bar.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 8),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func open(_ root: RemoteDirectory, location: String) {
        title.stringValue = location
        show(root, movement: .visit)
    }

    func reset() {
        previous = []
        next = []
        listing = nil
        address.stringValue = ""
        title.stringValue = ""
        table.reloadData()
    }

    /// Commit the address, history and rows together, only after successful navigation.
    func show(_ result: RemoteDirectory, movement: Movement) {
        let sameFolder = listing?.path == result.path
        let restore = sameFolder ? selected?.path : listing?.path
        let restoreDirectory = sameFolder ? selected?.isDirectory : true
        if let old = listing?.path, old != result.path {
            switch movement {
            case .back: _ = previous.popLast(); next.append(old)
            case .forward: _ = next.popLast(); previous.append(old)
            case .visit: previous.append(old); next.removeAll()
            case .refresh: break
            }
        }
        listing = result
        address.stringValue = result.path.path
        table.reloadData()
        table.deselectAll(nil)
        if let index = result.entries.firstIndex(where: {
            $0.path == restore && $0.isDirectory == restoreDirectory
        }) {
            table.selectRowIndexes([index], byExtendingSelection: false)
            table.scrollRowToVisible(index)
        } else if !result.entries.isEmpty { table.scrollRowToVisible(0) }
        empty.isHidden = !result.entries.isEmpty
        empty.stringValue = result.omittedCount > 0
            ? L10n.remoteUI("noneDisplayable") : L10n.remote("empty")
        updateButtons()
    }

    func focus() { window?.makeFirstResponder(table) }

    func shortcut(_ event: NSEvent) -> Bool {
        guard !busy, !isHidden, window?.attachedSheet == nil else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        for id in ["goToPath", "back", "forward", "goUp", "goDown", "refresh"] {
            let binding = KeyBindings.binding(id)
            guard !binding.key.isEmpty, binding.mods == flags,
                  binding.key.lowercased() == event.charactersIgnoringModifiers?.lowercased() else { continue }
            switch id {
            case "goToPath": address.selectText(nil)
            case "back": goBack()
            case "forward": goForward()
            case "goUp": goUp()
            case "goDown": activate(selected)
            default: refresh()
            }
            return true
        }
        return false
    }

    @objc private func goBack() { if let path = previous.last { onMove?(path, .back) } }
    @objc private func goForward() { if let path = next.last { onMove?(path, .forward) } }
    @objc private func goUp() {
        if let path = listing?.path, !path.isRoot { onMove?(path.parent, .visit) }
    }
    @objc private func refresh() { if let path = listing?.path { onMove?(path, .refresh) } }
    @objc private func enterAddress() {
        var raw = address.stringValue
        if raw.count > 1, raw.hasSuffix("/"), !raw.hasSuffix("//") { raw.removeLast() }
        address.stringValue = listing?.path.path ?? ""
        guard let path = try? RemotePath(raw) else { onInvalidPath?(); return }
        onMove?(path, .visit)
    }
    @objc private func chooseFile() { onUpload?() }
    @objc private func chooseDestination() { if let selected, !selected.isDirectory { onDownload?(selected) } }
    @objc private func endConnection() { onDisconnect?() }
    @objc private func activateClickedRow() { activate(entry(at: table.clickedRow)) }

    private func activate(_ entry: RemoteEntry?) {
        guard let entry, !busy else { return }
        if entry.isDirectory { onMove?(entry.path, .visit) } else { onDownload?(entry) }
    }

    private func updateButtons() {
        back.isEnabled = !busy && !previous.isEmpty
        forward.isEnabled = !busy && !next.isEmpty
        up.isEnabled = !busy && listing?.path.isRoot == false
        reload.isEnabled = !busy
        address.isEnabled = !busy
        table.isEnabled = !busy
        upload.isEnabled = !busy && listing != nil
        download.isEnabled = !busy && selected?.isDirectory == false
        disconnect.isEnabled = !busy
        if busy { address.stringValue = listing?.path.path ?? "" }
    }

    private func entry(at row: Int) -> RemoteEntry? {
        guard let entries = listing?.entries, entries.indices.contains(row) else { return nil }
        return entries[row]
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }
    func numberOfRows(in tableView: NSTableView) -> Int { listing?.entries.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, let item = entry(at: row) else { return nil }
        if id.rawValue == "name" {
            let cell = tableView.makeView(withIdentifier: id, owner: self) as? RemoteNameCell ?? RemoteNameCell()
            cell.identifier = id
            cell.configure(item)
            return cell
        }
        let field = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField ??
            NSTextField(labelWithString: "")
        field.identifier = id
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.textColor = .secondaryLabelColor
        field.lineBreakMode = .byTruncatingTail
        if id.rawValue == "size" {
            field.alignment = .right
            field.stringValue = item.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
        } else {
            field.stringValue = item.modified?.formatted(date: .numeric, time: .shortened) ?? ""
        }
        return field
    }
}

private final class RemoteNameCell: NSTableCellView {
    init() {
        super.init(frame: .zero)
        let icon = NSImageView()
        let name = NSTextField(labelWithString: "")
        name.lineBreakMode = .byTruncatingMiddle
        name.font = .systemFont(ofSize: 12)
        for view in [icon, name] as [NSView] {
            addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        imageView = icon
        textField = name
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            name.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            name.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: RemoteEntry) {
        let type = L10n.remote(item.isDirectory ? "folder" : "file")
        imageView?.image = NSImage.officialSymbol(item.isDirectory ? "folder.fill" : "doc",
                                                 fallback: "doc.text", accessibility: type)
        imageView?.toolTip = type
        imageView?.contentTintColor = item.isDirectory ? Theme.accent : .secondaryLabelColor
        textField?.stringValue = item.name
    }
}
