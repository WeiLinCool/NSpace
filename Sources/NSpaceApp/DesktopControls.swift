import AppKit
import NSpaceContracts

enum DesktopText {
    static let toggle = L10n.t("desktop.toggle")
    static let close = L10n.t("desktop.close")
    static let arrange = L10n.t("desktop.arrange")
    static let openWindow = L10n.t("desktop.openWindow")
    static let loading = L10n.t("desktop.loading")
    static let unavailable = L10n.t("desktop.unavailable")
    static let openFailed = L10n.t("desktop.openFailed")
}

/// 只有标题区能拖动整个小窗，图标区保留框选。
final class DesktopLocationLabel: NSTextField {
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

extension DesktopBrowserController {
    func makeHeader() -> NSStackView {
        func button(_ symbol: String, _ title: String, _ action: Selector, using control: NSButton = NSButton()) -> NSButton {
            control.image = .officialSymbol(symbol, fallback: "circle", accessibility: title)
            control.symbolConfiguration = .init(pointSize: 13, weight: .regular)
            control.imagePosition = .imageOnly
            control.isBordered = false
            control.bezelStyle = .accessoryBarAction
            control.setButtonType(.momentaryChange)
            control.contentTintColor = .secondaryLabelColor
            control.toolTip = title
            control.setAccessibilityLabel(title)
            control.target = self
            control.action = action
            control.widthAnchor.constraint(equalToConstant: 24).isActive = true
            control.heightAnchor.constraint(equalToConstant: 24).isActive = true
            return control
        }
        location.lineBreakMode = .byTruncatingMiddle
        location.font = .systemFont(ofSize: 12)
        location.textColor = .secondaryLabelColor
        location.setContentHuggingPriority(.defaultLow, for: .horizontal)
        location.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        windowButton.isEnabled = false
        let bar = NSStackView(views: [
            button("chevron.backward", L10n.t("menu.back"), #selector(goBack(_:)), using: backButton),
            button("chevron.forward", L10n.t("menu.forward"), #selector(goForward(_:)), using: forwardButton),
            button("desktopcomputer", L10n.t("sidebar.desktop"), #selector(returnToDesktop(_:)), using: homeButton),
            location,
            button("macwindow", DesktopText.openWindow, #selector(showInWindow(_:)), using: windowButton),
            button("arrow.up.arrow.down", DesktopText.arrange, #selector(showArrangement(_:))),
            button("arrow.clockwise", L10n.t("menu.refresh"), #selector(refresh(_:))),
            button("xmark", DesktopText.close, #selector(closeDesktop(_:))),
        ])
        bar.spacing = 4
        return bar
    }

    func updateHeader() {
        backButton.isEnabled = history.canGoBack
        forwardButton.isEnabled = history.canGoForward
        homeButton.isEnabled = !atRoot
        location.stringValue = atRoot ? L10n.t("sidebar.desktop") : history.current.lastPathComponent
        location.toolTip = history.current.path
    }

    @objc private func showArrangement(_ sender: NSButton) {
        arrangementMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 4), in: sender)
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, to menu: NSMenu, checked: Bool = false) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = checked ? .on : .off
        return item
    }

    func arrangementMenu() -> NSMenu {
        let menu = NSMenu(title: DesktopText.arrange)
        for key in SortSpec.Key.allCases {
            let item = add(L10n.t("column." + key.rawValue), #selector(changeSort(_:)), to: menu,
                           checked: model.sort.key == key)
            item.representedObject = key.rawValue
        }
        menu.addItem(.separator())
        for ascending in [true, false] {
            let label = ascending ? "settings.behavior.sort.asc" : "settings.behavior.sort.desc"
            add(L10n.t(label), #selector(changeDirection(_:)), to: menu,
                checked: model.sort.ascending == ascending).representedObject = ascending
        }
        if model.sort.key == .name {
            add(L10n.t("settings.foldersFirst"), #selector(toggleFoldersFirst(_:)), to: menu,
                checked: model.sort.foldersFirst)
        }
        menu.addItem(.separator())
        add(L10n.t("menu.toggleHidden"), #selector(toggleHiddenFiles(_:)), to: menu, checked: model.includeHidden)
        return menu
    }

    @objc private func changeSort(_ sender: NSMenuItem) {
        guard !stopped, let value = sender.representedObject as? String,
              let key = SortSpec.Key(rawValue: value) else { return }
        model.sort.key = key
    }
    @objc private func changeDirection(_ sender: NSMenuItem) {
        guard !stopped, let ascending = sender.representedObject as? Bool else { return }
        model.sort.ascending = ascending
    }
    @objc private func toggleFoldersFirst(_ sender: Any?) {
        if !stopped { model.sort.foldersFirst.toggle() }
    }

    func contextMenu(at path: IndexPath?) -> NSMenu {
        let menu = NSMenu()
        if path == nil {
            collection.deselectAll(nil)
        } else {
            add(L10n.t("menu.open"), #selector(openSelected(_:)), to: menu)
        }
        updateStatus()
        add(DesktopText.openWindow, #selector(showInWindow(_:)), to: menu)
        if coordinator() != nil {
            menu.addItem(.separator())
            if path != nil { add(L10n.t("menu.copy"), #selector(copy(_:)), to: menu) }
            add(L10n.t("menu.copyPath"), #selector(copyPath(_:)), to: menu)
            add(L10n.t("menu.copyNames"), #selector(copyNames(_:)), to: menu)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: DesktopText.arrange, action: nil, keyEquivalent: "").submenu = arrangementMenu()
        add(L10n.t("menu.refresh"), #selector(refresh(_:)), to: menu)
        menu.addItem(.separator())
        add(DesktopText.close, #selector(closeDesktop(_:)), to: menu)
        return menu
    }
}

extension DesktopBrowserController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard !stopped else { return false }
        switch item.action {
        case #selector(goBack(_:)): return history.canGoBack
        case #selector(goForward(_:)): return history.canGoForward
        case #selector(goUpFolder(_:)): return !atRoot
        case #selector(showInWindow(_:)): return canUseDirectory
        case #selector(openSelected(_:)), #selector(goDownFolder(_:)): return canUseDirectory && !selectedItems.isEmpty
        case #selector(copy(_:)): return canUseDirectory && coordinator() != nil && !selectedItems.isEmpty
        case #selector(copyNames(_:)), #selector(copyPath(_:)): return canUseDirectory && coordinator() != nil
        case #selector(toggleHiddenFiles(_:)): item.state = model.includeHidden ? .on : .off
        default: break
        }
        return true
    }
}
