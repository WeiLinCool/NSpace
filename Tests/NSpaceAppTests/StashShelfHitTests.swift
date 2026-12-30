import AppKit
import StashStore
import Testing
@testable import NSpaceApp

/// 只在不可见窗口内发送事件。截获待展示的菜单，浮条动作只做 hitTest。
@MainActor
@Suite(.serialized)
struct StashShelfHitTests {
    @Test(arguments: ["zh-Hans", "en"], [160, 200])
    func manageSurvivesHover(language: String, width: Int) async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appending(path: "nspace-uitest-shelf-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StashStore(directory: root)
        let controller = StashShelfController(store: store)
        let name = String(repeating: "Project-测试归档_", count: 6) + "-only.txt"

        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
        let file = resources.appending(path: "\(language).lproj/Localizable.strings")
        let strings = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: file))
        var presented: NSMenu?
        let shelf = StashShelfView(localize: { strings[$0] ?? $0 }, accentColor: { .controlAccentColor }) { menu, _ in
            presented = menu
        }
        let size = width == 160 ? NSSize(width: 600, height: 400) : NSSize(width: 1100, height: 700)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            #expect(!window.isVisible)
            window.close()
        }
        let content = try #require(window.contentView)
        let parent = try #require(content.superview)
        shelf.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(shelf)
        NSLayoutConstraint.activate([
            shelf.topAnchor.constraint(equalTo: content.topAnchor, constant: 36),
            shelf.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            shelf.widthAnchor.constraint(equalToConstant: CGFloat(width)),
        ])
        shelf.attach(controller)
        defer { controller.stop() }
        content.layoutSubtreeIfNeeded()
        let region = NSRect(x: 0, y: size.height - 36 - 148, width: CGFloat(width), height: 148)
        let label = try #require(shelf.subviews.compactMap { $0 as? NSTextField }.first)
        let group = try #require(shelf.subviews.compactMap { $0 as? NSStackView }.first)
        let manage = try #require(group.arrangedSubviews.compactMap { $0 as? NSButton }.first)
        try #require(manage.target === shelf && manage.action == NSSelectorFromString("showManageMenu:"))
        let bar = try #require(shelf.subviews.compactMap { $0 as? NSVisualEffectView }.first)
        let stack = try #require(bar.subviews.compactMap { $0 as? NSStackView }.first)
        let buttons = stack.arrangedSubviews.compactMap { $0 as? NSButton }
        let actions = [
            ("stash.copyHere", "performAction:", StashAction.copyHere.tag),
            ("stash.moveHere", "performAction:", StashAction.moveHere.tag),
            ("stash.airdrop", "performAction:", StashAction.airdrop.tag),
            ("stash.clear", "clearAll:", 0),
            ("stash.manage", "showManageMenu:", 0),
        ]

        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
        func hit(_ point: NSPoint) -> NSView? {
            content.hitTest(parent.convert(point, from: nil))
        }
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.enterExitEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        }
        func checkMenu(_ target: NSView?) throws {
            // 绝不向其他命中对象发送点击，即使布局回归。
            try #require(target === manage)
            presented = nil
            manage.performClick(nil)
            let menu = try #require(presented)
            #expect(menu.items.first?.title == name)
            #expect(menu.items.first?.submenu?.items.first?.title == strings["stash.remove"])
            #expect(menu.items.last?.title == strings["stash.clear"])
            for command in [StashAction.copyHere, .moveHere, .airdrop] {
                let item = try #require(menu.item(withTag: command.tag))
                #expect(item.title == strings[command.titleKey])
                #expect(item.target === shelf && item.action != nil)
            }
        }
        // 固定原始窗口坐标，不随布局改变取点，防止按钮移位时误判通过。
        let center = width == 160 ? NSPoint(x: 80, y: 239.5) : NSPoint(x: 100, y: 539.5)
        for count in 0...2 {
            if count > 0 {
                let url = root.appending(path: count == 1 ? name : "second.txt")
                try Data().write(to: url, options: .withoutOverwriting)
                try await store.add([url])
                for _ in 0..<100 where controller.items.count != count {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(controller.items.count == count)
            }
            content.layoutSubtreeIfNeeded()
            #expect(frame(shelf) == region)
            #expect(shelf.actionBarHidden && shelf.actionBarIsOverlay)
            #expect(abs(shelf.contentGroupCenterOffsetX) <= 2)
            #expect(label.isHidden == (count > 0))
            #expect(group.isHidden == (count == 0))
            let point = count == 1 && width == 160 ? NSPoint(x: 104.5, y: 239.5) : center
            let rect = frame(manage)
            let before = hit(point)
            if count > 0 { try checkMenu(before) }
            let exit = try event(.mouseExited, point)
            shelf.mouseEntered(with: try event(.mouseEntered, point))
            try await Task.sleep(for: .milliseconds(240))
            content.layoutSubtreeIfNeeded()
            let after = hit(point)
            if count == 0 {
                #expect(label.stringValue == strings["stash.empty"])
                #expect(region.contains(frame(label)))
                #expect(shelf.actionBarHidden)
                #expect(!manage.acceptsFirstResponder)
                #expect(!(before is NSButton) && !(after is NSButton))
                shelf.mouseExited(with: exit)
                continue
            }
            try checkMenu(after)
            #expect(rect == frame(manage))
            #expect(region.contains(rect))
            #expect(rect.height == 16)
            #expect(rect.width == (count == 1 ? CGFloat(width) - 16 : 32))
            #expect(manage.title == (count == 1 ? name : "2"))
            let cell = try #require(manage.cell)
            let title = cell.titleRect(forBounds: manage.bounds)
            #expect(cell.usesSingleLineMode)
            #expect(manage.lineBreakMode == .byTruncatingMiddle)
            #expect(manage.bounds.contains(title))
            #expect(title.maxX <= cell.imageRect(forBounds: manage.bounds).minX)
            #expect((manage.attributedTitle.size().width > title.width) == (count == 1))
            #expect(manage.isAccessibilityElement())
            #expect(manage.accessibilityRole() == .button)
            #expect(manage.accessibilityLabel() == strings["stash.manage"])
            #expect(manage.accessibilityValue() as? String == manage.title)
            presented = nil
            #expect(manage.accessibilityPerformPress())
            #expect(presented?.items.first?.title == name)
            #expect(!shelf.actionBarHidden)
            #expect(region.contains(frame(bar)))
            #expect(frame(bar).minY == rect.maxY + 4)
            #expect(frame(bar).size == NSSize(width: 132, height: 28))
            #expect(buttons.count == actions.count)
            for (button, (key, selector, tag)) in zip(buttons, actions) {
                let bounds = frame(button)
                #expect(bounds.size == NSSize(width: 20, height: 20))
                #expect(!rect.intersects(bounds))
                #expect(button.target === shelf && button.isEnabled)
                #expect(button.action == NSSelectorFromString(selector) && button.tag == tag)
                #expect(button.toolTip == strings[key])
                #expect(button.accessibilityLabel() == strings[key])
                #expect(button.isAccessibilityElement())
                #expect(button.accessibilityRole() == .button)
                #expect(button.acceptsFirstResponder)
                #expect(hit(NSPoint(x: bounds.midX, y: bounds.midY)) === button)
            }
            shelf.mouseExited(with: exit)
            #expect(shelf.actionBarHidden)
            #expect(buttons.allSatisfy { !$0.acceptsFirstResponder })
            for button in buttons {
                let bounds = frame(button)
                #expect(hit(NSPoint(x: bounds.midX, y: bounds.midY)) !== button)
            }
            #expect(hit(point) === manage)
            presented = nil
            try pressSpace(on: manage, in: window)
            #expect(presented?.items.first?.title == name)
            #expect(await store.all().count == count)
        }
        // 离开或开始拖入会取消待显示的浮条。
        shelf.mouseEntered(with: try event(.mouseEntered, center))
        shelf.mouseExited(with: try event(.mouseExited, center))
        try await Task.sleep(for: .milliseconds(240))
        #expect(shelf.actionBarHidden)
        shelf.mouseEntered(with: try event(.mouseEntered, center))
        shelf.dropHighlight(true)
        shelf.dropHighlight(false)
        try await Task.sleep(for: .milliseconds(240))
        #expect(shelf.actionBarHidden)
        #expect(hit(center) === manage)
    }

    private func pressSpace(on manage: NSButton, in window: NSWindow) throws {
        try #require(window.makeFirstResponder(manage))
        try #require(window.firstResponder === manage)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let key = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: " ",
                charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
            if type == .keyDown { manage.keyDown(with: key) } else { manage.keyUp(with: key) }
        }
    }
}
