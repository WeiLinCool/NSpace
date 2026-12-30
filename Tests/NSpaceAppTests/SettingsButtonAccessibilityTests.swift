import AppKit
import Testing
@testable import NSpaceApp

@MainActor
struct SettingsButtonAccessibilityTests {
    private func resources(_ language: String) throws -> Bundle {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try #require(Bundle(url: root.appendingPathComponent("Resources/\(language).lproj")))
    }

    private func offscreenWindow() -> NSWindow {
        _ = NSApplication.shared
        return NSWindow(contentRect: NSRect(x: -500, y: -500, width: 320, height: 100),
                        styleMask: [.titled], backing: .buffered, defer: false)
    }

    private enum Activation: CaseIterable { case click, space, press }

    /// 按键交给离屏窗口分发，不发送到系统事件队列。
    private func activate(_ button: NSButton, via activation: Activation, in window: NSWindow) throws {
        switch activation {
        case .click:
            button.performClick(nil)
        case .press:
            #expect(button.accessibilityPerformPress())
        case .space:
            try #require(window.makeFirstResponder(button))
            try #require(window.firstResponder === button)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let key = try #require(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
                window.sendEvent(key)
            }
        }
    }

    @Test(arguments: ["en", "zh-Hans"])
    func accentSelectionTracksEveryActivation(_ language: String) throws {
        let window = offscreenWindow()
        let bundle = try resources(language)
        let names = language == "en"
            ? ["System", "Red", "Orange", "Yellow", "Green", "Blue", "Indigo", "Purple", "Pink"]
            : ["系统", "红", "橙", "黄", "绿", "蓝", "靛", "紫", "粉"]
        var changes: [String?] = []
        let row = AccentColorRow(selectedHex: nil, bundle: bundle) { changes.append($0) }
        window.contentView = row
        #expect(row.accessibilityRole() == .radioGroup)
        #expect(row.accessibilityLabel() == (language == "en" ? "Accent Color" : "主题色"))
        let buttons = try #require(row.accessibilityChildren() as? [NSButton])
        try #require(buttons.count == names.count)
        func verify(_ index: Int) {
            row.layoutSubtreeIfNeeded()
            #expect(row.accessibilityValue() as? NSButton === buttons[index])
            for (i, button) in buttons.enumerated() {
                let selected = i == index
                #expect(button.tag == i - 1)
                #expect(button.frame.size == NSSize(width: 16, height: 16))
                #expect(button.isAccessibilityElement())
                #expect(button.accessibilityRole() == .radioButton)
                #expect(button.accessibilityLabel() == names[i])
                #expect(button.accessibilityHelp() == names[i])
                #expect(button.isAccessibilitySelected() == selected)
                #expect((button.accessibilityValue() as? NSNumber)?.intValue == (selected ? 1 : 0))
                #expect(button.state == (selected ? .on : .off))
                #expect(button.layer?.borderWidth == (selected ? 2 : 0))
                #expect((button.image != nil) == (selected || i == 0))
            }
        }
        verify(0)
        #expect(changes.isEmpty)
        for activation in Activation.allCases {
            for index in [1, 2, 0, 3, 4, 5, 6, 7, 8, 8, 0] {
                changes.removeAll()
                try activate(buttons[index], via: activation, in: window)
                #expect(changes == [index == 0 ? nil : Theme.accentPalette[index - 1].hex])
                verify(index)
            }
        }
        for (hex, index) in [("ff3b30", 1), ("invalid", 0)] {
            let restored = AccentColorRow(selectedHex: hex, bundle: bundle) { _ in Issue.record("Unexpected write") }
            #expect(restored.accessibilityValue() as? NSButton === restored.arrangedSubviews[index])
        }
    }

    /// 只记下调用目标，避免重建应用菜单和重新注册全局快捷键。
    @MainActor
    private final class ResetTarget: NSObject {
        var calls: [String] = []
        @objc func reset(_ sender: NSButton) {
            if let id = sender.identifier?.rawValue { calls.append(id) }
        }
    }

    @Test(arguments: ["en", "zh-Hans"])
    func everyResetNamesAndTargetsItsOwnCommand(_ language: String) throws {
        let window = offscreenWindow()
        let bundle = try resources(language)
        let target = ResetTarget()
        var labels = Set<String>(), hints = Set<String>()
        let entries = KeyBindings.registry
        try #require(entries.count >= 56)
        for entry in entries {
            let command = bundle.localizedString(forKey: entry.titleKey, value: nil, table: nil)
            #expect(command != entry.titleKey)
            let button = SettingsIconButton.shortcutReset(id: entry.id, command: command, target: target,
                                                          action: #selector(ResetTarget.reset(_:)), bundle: bundle)
            window.contentView = button
            #expect(button.isAccessibilityElement())
            #expect(button.accessibilityRole() == .button)
            #expect(button.title.isEmpty && !button.isBordered && button.image != nil)
            let label = try #require(button.accessibilityLabel())
            let help = try #require(button.accessibilityHelp())
            #expect(label.contains(command) && label.contains(language == "en" ? "Reset" : "恢复"))
            #expect(help.contains(command) && help.contains(language == "en" ? "default" : "默认"))
            #expect(button.toolTip == label)
            labels.insert(label)
            hints.insert(help)
            for activation in Activation.allCases {
                target.calls.removeAll()
                try activate(button, via: activation, in: window)
                #expect(target.calls == [entry.id])
            }
        }
        #expect(labels.count == entries.count)
        #expect(hints.count == entries.count)
    }
}
