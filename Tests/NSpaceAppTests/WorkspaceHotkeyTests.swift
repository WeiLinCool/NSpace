import AppKit
import SessionStore
import Testing
@testable import NSpaceApp

/// 不创建 NSApplication、不注册真实按键、不使用标准偏好域。
@MainActor
@Suite struct WorkspaceHotkeyTests {
    @MainActor
    private final class Fixture {
        var data: Data?
        var events: [UInt32: GlobalHotkeyChord] = [:]
        var releases: [UInt32] = []
        var fail = false
        var localKey: String?
        lazy var registry = GlobalHotkeyRegistry { [unowned self] chord, id in
            if fail { throw GlobalHotkeyError.unavailable }
            events[id] = chord
            return { [unowned self] in
                releases.append(id)
                events[id] = nil
            }
        }
        lazy var bindings = WorkspaceHotkeys(registry: registry, conflicts: { [unowned self] shortcut in
            shortcut.matches(key: localKey ?? "", mods: [.command])
        }, save: { [unowned self] in data = $0 })

        var owner: ObjectIdentifier { ObjectIdentifier(self) }

        func tab(_ id: UUID, path: String = "/same", pane: Int = 0, index: Int = 0) -> WorkspaceHotkeyTarget {
            var tab = SessionTab(path: path, sortKey: "size", viewMode: 2)
            tab.workspaceID = id
            return WorkspaceHotkeyTarget(id: id, owner: owner, windowIndex: 0, paneIndex: pane, tabIndex: index,
                                         pane: SessionPane(tab: tab))
        }

        func update(_ tabs: WorkspaceHotkeyTarget...) {
            bindings.update(tabs, owners: [owner])
        }
    }

    private let first = WorkspaceHotkey(mods: [.control, .option], code: 0, key: "a", display: "⌃⌥A")
    private let second = WorkspaceHotkey(mods: [.control, .option], code: 11, key: "b", display: "⌃⌥B")

    @Test func unconfiguredOrInvalidKeysNeverRegister() {
        let f = Fixture(), id = UUID()
        f.bindings.restore(nil)
        f.bindings.restore(Data([0xff]))
        f.update(f.tab(id))
        for mods: NSEvent.ModifierFlags in [[], .shift, .capsLock] {
            let invalid = WorkspaceHotkey(mods: mods, code: 0, key: "a", display: "A")
            #expect(throws: GlobalHotkeyError.invalid) { try f.bindings.set(invalid, for: id) }
        }
        #expect(throws: GlobalHotkeyError.unavailable) { try f.bindings.set(first, for: UUID()) }
        #expect(f.data == nil)
        #expect(f.events.isEmpty)
    }

    @Test func identitySurvivesRenameReorderAndDuplicatePaths() throws {
        let f = Fixture(), a = UUID(), b = UUID()
        f.update(f.tab(a), f.tab(b, index: 1))
        try f.bindings.set(first, for: b)
        let event = try #require(f.events.keys.first)
        let moved = f.tab(b, path: "/renamed", pane: 2)
        f.update(moved, f.tab(a, index: 1))
        #expect(f.bindings.destination(for: b) == .live(moved))
        #expect(f.bindings.destination(for: a) == nil)
        #expect(f.registry.action(for: event) == .workspace(b))
        #expect(f.releases.isEmpty)
        // 同一窗口删除标签，其他标签即便占据原下标也不能继承快捷键。
        f.update(f.tab(a, pane: 2))
        #expect(f.bindings.destination(for: b) == nil)
        #expect(f.registry.action(for: event) == nil)
        #expect(f.releases == [event])
        #expect(f.data == nil)
    }

    @Test func closedWindowReopensLastSessionAndClearSurvivesRestart() throws {
        let f = Fixture(), id = UUID()
        f.update(f.tab(id))
        try f.bindings.set(first, for: id)
        let last = f.tab(id, path: "/latest", pane: 1, index: 3)
        f.update(last)
        f.bindings.update([], owners: [])
        #expect(f.bindings.destination(for: id) == .reopen(last.pane))
        let next = Fixture()
        let persisted = try #require(f.data)
        next.bindings.restore(persisted)
        #expect(next.bindings.shortcut(for: id) == first)
        #expect(next.events.count == 1)
        #expect(next.bindings.destination(for: id) == .reopen(last.pane))
        let reopened = next.tab(id, path: "/latest")
        next.update(reopened)
        #expect(next.bindings.destination(for: id) == .live(reopened))
        next.bindings.clear(id)
        next.bindings.clear(id)
        #expect(next.events.isEmpty && next.releases.count == 1)
        #expect(next.data == nil)
        next.bindings.restore(next.data)
        #expect(next.events.isEmpty)
    }

    @Test func collapsedPanesRemainAddressableInIndependentTabGroups() throws {
        let f = Fixture()
        let left = f.tab(UUID(), path: "/left")
        let right = f.tab(UUID(), path: "/right", pane: 1, index: 1)
        let single = SessionWindow(layoutRaw: PaneLayout.single.rawValue, panes: [left.pane], activePaneIndex: 0)
        let secondary = SessionPaneTabs(tabs: [f.tab(UUID()).pane, right.pane], activeIndex: 0)
        let snapshot = SessionWorkspaces(workspaces: [single], activeWorkspace: 0, secondaryPaneTabs: [secondary])
        let targets = WorkspaceHotkeyTarget.collect(snapshot, owner: f.owner, windowIndex: 0, identity: \.workspaceID)
        #expect(targets.count == 3)
        #expect(targets.first == left && targets.last == right)
        #expect(right.revealingLayout(from: .single) == .dualH)
        #expect(right.revealingLayout(from: .dualV) == .dualV)
        #expect(f.tab(UUID(), pane: 2).revealingLayout(from: .dualH) == .tripleH)
        #expect(f.tab(UUID(), pane: 3).revealingLayout(from: .tripleH) == .quad)
        f.bindings.update(targets, owners: [f.owner])
        try f.bindings.set(first, for: right.id)
        #expect(f.bindings.destination(for: right.id) == .live(right))
    }

    @Test func closingOneWindowNeverTargetsAnIdenticalTabInAnotherWindow() throws {
        let f = Fixture(), other = Fixture()
        let a = f.tab(UUID()), b = other.tab(UUID())
        f.bindings.update([a, b], owners: [f.owner, other.owner])
        try f.bindings.set(first, for: a.id)
        try f.bindings.set(second, for: b.id)
        f.bindings.update([b], owners: [other.owner])
        #expect(f.bindings.destination(for: a.id) == .reopen(a.pane))
        #expect(f.bindings.destination(for: b.id) == .live(b))
        #expect(f.bindings.closed.map(\.id) == [a.id])
        f.bindings.clear(a.id)
        #expect(f.bindings.shortcut(for: b.id) == second)
        #expect(f.events.count == 1)
    }

    @Test func restoredManagerRoutesBySnapshotIDAndEvictionReleasesIt() throws {
        let f = Fixture()
        let same = SessionPane(tab: SessionTab(path: "/same"))
        let manager = try #require(WorkspaceManager(restoring: SessionPaneTabs(tabs: [same, same], activeIndex: 1)))
        func project(_ manager: WorkspaceManager) {
            let primary = manager.snapshot
            let slots = primary.tabs.map {
                SessionWindow(layoutRaw: PaneLayout.single.rawValue, panes: [$0], activePaneIndex: 0)
            }
            let saved = SessionWorkspaces(workspaces: slots, activeWorkspace: primary.activeIndex)
            let live = WorkspaceHotkeyTarget.collect(saved, owner: f.owner, windowIndex: 0, identity: \.workspaceID)
            f.bindings.update(live, owners: [f.owner])
        }
        project(manager)
        let id = try #require(manager.snapshot.tabs.last?.tab.workspaceID)
        try f.bindings.set(first, for: id)
        manager.syncActive(SessionPane(tab: SessionTab(path: "/changed")), history: ([], []))
        manager.duplicate(at: 1, limit: 0)
        #expect(manager.close(at: 0))
        let data = try JSONEncoder().encode(manager.snapshot)
        let restored = try #require(WorkspaceManager(restoring: JSONDecoder().decode(SessionPaneTabs.self, from: data)))
        project(restored)
        guard case .live(let target) = f.bindings.destination(for: id) else {
            Issue.record("Restoring a tab lost its binding")
            return
        }
        #expect(target.tabIndex == 0)
        #expect(target.pane.tab.path == "/changed")
        restored.append(same, limit: 2, history: ([], []))
        project(restored)
        #expect(f.bindings.destination(for: id) == nil)
        #expect(f.events.isEmpty && f.data == nil)
    }

    @Test func toggleAndWorkspaceConflictsAreSymmetricAndReleaseIndependently() throws {
        let f = Fixture(), a = UUID(), b = UUID()
        f.update(f.tab(a), f.tab(b, index: 1))
        try f.registry.bind(first.chord, to: .toggle)
        let toggle = try #require(f.events.keys.first)
        #expect(throws: GlobalHotkeyError.conflict) { try f.bindings.set(first, for: a) }
        try f.bindings.set(second, for: a)
        let alias = WorkspaceHotkey(mods: [.control, .option, .capsLock], code: 11, key: "x", display: "X")
        #expect(throws: GlobalHotkeyError.conflict) { try f.bindings.set(alias, for: b) }
        #expect(throws: GlobalHotkeyError.conflict) { try f.registry.bind(second.chord, to: .toggle) }
        #expect(f.registry.action(for: toggle) == .toggle)
        f.registry.remove(.toggle)
        #expect(f.events.count == 1)
        try f.bindings.set(first, for: b)
        #expect(f.events.count == 2)
        f.registry.removeAll()
        f.registry.removeAll()
        #expect(f.events.isEmpty)
        #expect(Set(f.releases).count == 3 && f.releases.count == 3)
    }

    @Test func failedReplacementKeepsOldBindingAndLateEventsAreIgnored() throws {
        let f = Fixture(), id = UUID()
        f.update(f.tab(id))
        try f.bindings.set(first, for: id)
        let event = try #require(f.events.keys.first)
        let original = f.data
        f.fail = true
        #expect(throws: GlobalHotkeyError.unavailable) { try f.bindings.set(second, for: id) }
        #expect(f.bindings.shortcut(for: id) == first)
        #expect(f.data == original)
        #expect(f.registry.action(for: event) == .workspace(id))
        #expect(f.releases.isEmpty)
        f.fail = false
        try f.bindings.set(second, for: id)
        #expect(f.registry.action(for: event) == nil)
        #expect(f.events.count == 1 && f.releases == [event])
        #expect(f.bindings.shortcut(for: id) == second)
        f.bindings.revalidate()
        #expect(f.releases == [event])
    }

    @Test func localNumberKeysAndLaterMenuChangesTakePriority() throws {
        let f = Fixture(), id = UUID()
        f.update(f.tab(id))
        for i in 1...9 {
            let entry = try #require(KeyBindings.entry("workspace\(i)"))
            let key = WorkspaceHotkey(mods: [.command], code: 18, key: String(i), display: "⌘\(i)")
            #expect(key.matches(key: entry.defaultKey, mods: entry.defaultMods))
            f.localKey = entry.defaultKey
            #expect(throws: GlobalHotkeyError.conflict) { try f.bindings.set(key, for: id) }
        }
        let key = WorkspaceHotkey(mods: [.command], code: 40, key: "k", display: "⌘K")
        try f.bindings.set(key, for: id)
        let data = try #require(f.data)
        f.localKey = "k"
        f.bindings.revalidate()
        #expect(f.events.isEmpty)
        #expect(f.bindings.failures[id] == .conflict)
        #expect(f.bindings.destination(for: id) == nil)
        f.localKey = nil
        f.fail = true
        f.bindings.restore(data)
        #expect(f.bindings.failures[id] == .unavailable)
        #expect(f.data == data)
        f.fail = false
        f.bindings.revalidate()
        #expect(f.bindings.failures.isEmpty)
        #expect(f.events.count == 1)
    }
}
