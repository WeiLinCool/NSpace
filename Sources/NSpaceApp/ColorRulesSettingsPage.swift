import AppKit
import ColorRulesEngine

private extension L10n {
    static func colorRule(_ key: String) -> String {
        NSLocalizedString(key, tableName: "ColorRules", comment: "")
    }
}

struct ColorRulesSettingsPage: SettingsPage {
    var pageTitleKey: String { "settings.tab.colorRules" }
    func makeView() -> NSView { ColorRulesEditor() }
}

@MainActor
private final class ColorRulesEditor: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let bridge = ColorRulesBridge.shared
    private let table = NSTableView()
    private let master = NSButton(checkboxWithTitle: L10n.colorRule("master"), target: nil, action: nil)
    private let enabled = NSButton(checkboxWithTitle: L10n.colorRule("enabled"), target: nil, action: nil)
    private let match = NSPopUpButton()
    private let pattern = NSTextField()
    private let palette = NSPopUpButton()
    private let preview = FileColorMark()
    private let empty = NSTextField(labelWithString: L10n.colorRule("empty"))
    private let message = NSTextField(wrappingLabelWithString: "")
    private let notice = NSStackView()
    private let fieldSpacer = NSView()
    private let save = NSButton(title: "", target: nil, action: nil)
    private let cancel = NSButton(title: L10n.t("common.cancel"), target: nil, action: nil)
    private let retry = NSButton(title: L10n.colorRule("retry"), target: nil, action: nil)
    private lazy var add = tool("plus", "add", #selector(beginAdd))
    private lazy var remove = tool("minus", "remove", #selector(deleteRule))
    private lazy var up = tool("chevron.up", "up", #selector(moveRule(_:)))
    private lazy var down = tool("chevron.down", "down", #selector(moveRule(_:)))

    private var rules: [ColorRule] { bridge.snapshot?.rules ?? [] }
    private var base = ColorRule(match: .extensions, color: .blue)
    private var creating = true
    private var busy = false
    private var selecting = false
    private var commandFailed = false
    private var lastSelected = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
        NotificationCenter.default.addObserver(
            self, selector: #selector(snapshotChanged(_:)), name: ColorRulesBridge.didChange, object: nil)
        showRule(at: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func tool(_ symbol: String, _ key: String, _ action: Selector) -> NSButton {
        let title = L10n.colorRule(key)
        let image = NSImage.officialSymbol(symbol, accessibility: title)
        let button = NSButton(title: image == nil ? title : "", target: self, action: action)
        button.image = image
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        if image != nil {
            button.imagePosition = .imageOnly
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        return button
    }

    private func build() {
        let header = NSStackView(views: [master, NSView(), add, remove, up, down])
        header.distribution = .fill
        header.spacing = 4
        let hint = NSTextField(wrappingLabelWithString: L10n.colorRule("priority"))
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 11)

        let column = NSTableColumn(identifier: .init("rule"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.rowHeight = 24
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(L10n.t("settings.tab.colorRules"))
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        let list = NSView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 12)
        list.addSubview(scroll)
        list.addSubview(empty)

        match.addItems(withTitles: ColorRule.Match.allCases.map { L10n.colorRule("match." + $0.rawValue) })
        palette.addItems(withTitles: FileColor.allCases.map(\.title))
        pattern.delegate = self
        pattern.usesSingleLineMode = true
        pattern.lineBreakMode = .byTruncatingTail
        pattern.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pattern.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pattern.target = self
        pattern.action = #selector(saveRule)
        match.setAccessibilityLabel(L10n.colorRule("condition"))
        palette.setAccessibilityLabel(L10n.colorRule("color"))
        for control in [match, palette, enabled] {
            control.target = self
            control.action = #selector(draftChanged)
        }
        master.action = #selector(toggleAll)
        save.action = #selector(saveRule)
        cancel.action = #selector(cancelEdit)
        retry.action = #selector(retryAction)
        for control in [master, enabled, match, pattern, palette, save, cancel, retry] {
            control.controlSize = .small
            control.font = .systemFont(ofSize: 12)
            control.target = self
        }
        let fields = NSStackView(views: [match, pattern, fieldSpacer, preview, palette])
        fields.distribution = .fill
        fields.spacing = 8
        let actions = NSStackView(views: [enabled, NSView(), cancel, save])
        actions.distribution = .fill
        actions.spacing = 8
        message.font = .systemFont(ofSize: 11)
        message.textColor = .systemRed
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        notice.addArrangedSubview(message)
        notice.addArrangedSubview(retry)
        notice.spacing = 8

        let rows = [header, hint, list, fields, actions, notice]
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for row in rows {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: list.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: list.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            empty.centerXAnchor.constraint(equalTo: list.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: list.centerYAnchor),
            preview.widthAnchor.constraint(equalToConstant: 12),
            preview.heightAnchor.constraint(equalToConstant: 12),
        ])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rules.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rules.indices.contains(row) else { return nil }
        let cell = tableView.makeView(withIdentifier: .init("rule"), owner: self) as? RuleCell ?? RuleCell()
        cell.show(rules[row])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, !busy else { return }
        beginDraft(at: table.selectedRow)
    }

    private func showRule(at row: Int) {
        selecting = true
        table.reloadData()
        if rules.indices.contains(row) {
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
        } else {
            table.deselectAll(nil)
        }
        selecting = false
        beginDraft(at: row)
    }

    private func beginDraft(at row: Int) {
        creating = !rules.indices.contains(row)
        if !creating { lastSelected = row }
        base = creating ? ColorRule(match: .extensions, color: .blue) : rules[row]
        match.selectItem(at: ColorRule.Match.allCases.firstIndex(of: base.match)!)
        palette.selectItem(at: FileColor.allCases.firstIndex(of: base.color)!)
        pattern.stringValue = base.value
        enabled.state = base.isEnabled ? .on : .off
        master.state = bridge.snapshot?.isEnabled == true ? .on : .off
        save.title = L10n.colorRule(creating ? "create" : "apply")
        draftChanged()
    }

    private var draft: ColorRule {
        ColorRule(id: base.id, match: ColorRule.Match.allCases[match.indexOfSelectedItem],
                  value: pattern.stringValue, color: FileColor.allCases[palette.indexOfSelectedItem],
                  isEnabled: enabled.state == .on)
    }

    func controlTextDidChange(_ notification: Notification) { draftChanged() }

    @objc private func draftChanged() {
        commandFailed = false
        refreshControls()
    }

    private func refreshControls() {
        let rule = draft
        let dirty = rule != base
        let valid = rule.isValid
        let ready = !busy && bridge.snapshot != nil
        let browsing = ready && !dirty && !creating
        let row = table.selectedRow
        empty.isHidden = bridge.snapshot == nil || !rules.isEmpty
        master.isEnabled = ready && !dirty
        table.isEnabled = ready && !dirty
        add.isEnabled = ready && !dirty
        remove.isEnabled = browsing && row >= 0
        up.isEnabled = browsing && row > 0
        down.isEnabled = browsing && row >= 0 && row + 1 < rules.count
        match.isEnabled = ready
        palette.isEnabled = ready
        enabled.isEnabled = ready
        preview.color = rule.color
        fieldSpacer.isHidden = rule.match.requiresValue
        pattern.isHidden = !rule.match.requiresValue
        pattern.isEnabled = ready && rule.match.requiresValue
        pattern.setAccessibilityLabel(match.title)
        switch rule.match {
        case .extensions: pattern.placeholderString = L10n.colorRule("extensionsHint")
        case .typeIdentifier: pattern.placeholderString = L10n.colorRule("typeHint")
        default: pattern.placeholderString = rule.match.requiresValue ? L10n.colorRule("nameHint") : nil
        }
        cancel.isEnabled = ready && (dirty || (creating && !rules.isEmpty))
        save.isEnabled = ready && valid && (creating || dirty)
        let problem = bridge.loadError ?? bridge.snapshot?.saveError
        retry.isHidden = problem == nil
        retry.isEnabled = !busy && !dirty
        if let problem {
            message.stringValue = L10n.colorRule("error." + problem.rawValue)
        } else if commandFailed {
            message.stringValue = L10n.colorRule("error.invalidChange")
        } else if dirty && !valid {
            message.stringValue = L10n.colorRule("error.invalidRule")
        } else {
            message.stringValue = ""
        }
        notice.isHidden = message.stringValue.isEmpty
    }

    @objc private func snapshotChanged(_ notification: Notification) {
        if !busy { showRule(at: max(0, table.selectedRow)) }
    }

    @objc private func beginAdd() {
        showRule(at: -1)
        window?.makeFirstResponder(pattern)
    }

    @objc private func cancelEdit() { showRule(at: lastSelected) }

    @objc private func toggleAll() {
        submit(.enableAll(master.state == .on), select: table.selectedRow)
    }

    @objc private func deleteRule() {
        guard remove.isEnabled else { return }
        submit(.remove(base.id), select: min(table.selectedRow, rules.count - 2))
    }

    @objc private func moveRule(_ sender: NSButton) {
        let target = table.selectedRow + (sender === up ? -1 : 1)
        guard sender.isEnabled, rules.indices.contains(target) else { return }
        submit(.move(base.id, to: target), select: target)
    }

    @objc private func saveRule() {
        guard save.isEnabled else { return }
        submit(creating ? .add(draft) : .update(draft), select: creating ? rules.count : table.selectedRow)
    }

    @objc private func retryAction() {
        if bridge.loadError != nil {
            busy = true
            refreshControls()
            Task {
                await bridge.reload()
                busy = false
                showRule(at: 0)
            }
        } else {
            submit(.retrySave, select: table.selectedRow)
        }
    }

    private func submit(_ command: ColorRulesCommand, select row: Int) {
        guard !busy else { return }
        busy = true
        refreshControls()
        Task {
            do {
                try await bridge.send(command)
                busy = false
                showRule(at: row)
            } catch {
                busy = false
                commandFailed = true
                refreshControls()
            }
        }
    }
}

@MainActor
private final class RuleCell: NSTableCellView {
    private let mark = FileColorMark()
    private let title = NSTextField(labelWithString: "")
    private let state = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = .init("rule")
        textField = title
        title.font = .systemFont(ofSize: 12)
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        state.font = .systemFont(ofSize: 11)
        state.textColor = .secondaryLabelColor
        let row = NSStackView(views: [mark, title, state])
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: 12),
            mark.heightAnchor.constraint(equalToConstant: 12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ rule: ColorRule) {
        mark.color = rule.color
        let label = L10n.colorRule("match." + rule.match.rawValue)
        title.stringValue = rule.match.requiresValue ? label + "  " + rule.value : label
        title.textColor = rule.isEnabled ? .labelColor : .secondaryLabelColor
        state.stringValue = rule.isEnabled ? rule.color.title : L10n.colorRule("disabled")
        toolTip = title.stringValue
    }
}
