import AppKit

/// 设置中的无标题按钮。只响应自身获焦时的空格，不注册会抢占搜索或录制的快捷键。
@MainActor
class SettingsIconButton: NSButton {
    override var acceptsFirstResponder: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }

    override func keyDown(with event: NSEvent) {
        guard window?.firstResponder === self, event.keyCode == 49,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        if acceptsFirstResponder && !event.isARepeat { performClick(nil) }
    }

    override func accessibilityPerformPress() -> Bool {
        guard acceptsFirstResponder else { return false }
        performClick(nil)
        return true
    }

    static func shortcutReset(id: String, command: String, target: AnyObject, action: Selector,
                              bundle: Bundle = .main) -> SettingsIconButton {
        func text(_ key: String, _ name: String) -> String {
            let format = NSLocalizedString(key, tableName: "ShortcutReset", bundle: bundle, comment: "")
            return String(format: format, name)
        }
        // 菜单切换与 Tab 循环共用上/下一个工作区的标题。即使用户清空快捷键也要能区分。
        let isCycle = id == "cycleWorkspace" || id == "cycleWorkspaceBack"
        let name = isCycle ? text("tabCycle", command) : command
        let label = text("label", name)
        let button = SettingsIconButton()
        button.identifier = .init(id)
        button.target = target
        button.action = action
        button.title = ""
        button.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.toolTip = label
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel(label)
        button.setAccessibilityHelp(text("help", name))
        return button
    }
}
