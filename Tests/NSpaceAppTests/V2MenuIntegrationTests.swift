import AppKit
import SessionStore
import Testing
@testable import NSpaceApp

@MainActor
struct V2MenuIntegrationTests {
    @Test func workspaceIdentityFollowsTheTabAcrossNavigationAndRestore() throws {
        let original = SessionPane(tab: SessionTab(path: "/same"))
        let legacy = SessionPaneTabs(tabs: [original, original], activeIndex: 0)
        let tabs = try #require(WorkspaceManager(restoring: legacy))
        let first = try #require(tabs.snapshot.tabs[0].tab.workspaceID)
        let second = try #require(tabs.snapshot.tabs[1].tab.workspaceID)
        #expect(first != second)
        #expect(tabs.activeState == original)

        let changed = SessionPane(tab: SessionTab(path: "/changed"))
        tabs.syncActive(changed, history: ([], []))
        tabs.duplicate(at: 0, limit: 0)
        let copy = try #require(tabs.snapshot.tabs[2].tab.workspaceID)
        #expect(copy != first && copy != second)
        #expect(tabs.close(at: 2))
        #expect(tabs.reopenLastClosed(limit: 0))
        let data = try JSONEncoder().encode(tabs.snapshot)
        let snapshot = try JSONDecoder().decode(SessionPaneTabs.self, from: data)
        let restored = try #require(WorkspaceManager(restoring: snapshot))
        #expect(restored.snapshot.tabs.compactMap(\.tab.workspaceID) == [first, second, copy])
        #expect(restored.activeState == changed)
    }

    @Test func commandsFollowTheRegistryAndKeepExistingActions() throws {
        let app = NSApplication.shared
        let previousMain = app.mainMenu
        let previousWindows = app.windowsMenu
        defer {
            app.mainMenu = previousMain
            app.windowsMenu = previousWindows
        }
        app.mainMenu = MainMenu.build()
        let commands: [(String, String, Selector)] = [
            ("browseArchive", "menu.file", #selector(MainWindowController.browseArchive(_:))),
            ("folderSync", "menu.file", #selector(MainWindowController.showFolderSync(_:))),
            ("remoteLocations", "menu.go", #selector(AppDelegate.showRemoteLocations(_:))),
            ("quickLaunch", "menu.go", #selector(MainWindowController.showQuickLaunch(_:))),
            ("toggleDesktop", "menu.view", #selector(DesktopController.toggleDesktop(_:))),
        ]
        for (id, owner, selector) in commands {
            let entry = try #require(KeyBindings.entry(id))
            let hit = try #require(MainMenu.uiTestMenuItem(for: selector))
            #expect(hit.ownerTitle == L10n.t(owner))
            #expect(hit.item.title == L10n.t(entry.titleKey))
            let current = KeyBindings.binding(id)
            #expect(hit.item.keyEquivalent == current.key)
            #expect(hit.item.keyEquivalentModifierMask == current.mods)
            if !entry.defaultKey.isEmpty {
                let matches = KeyBindings.registry.filter {
                    $0.defaultKey == entry.defaultKey && $0.defaultMods == entry.defaultMods
                }
                #expect(matches.map(\.id) == [id])
            }
        }
        let open = try #require(MainMenu.uiTestMenuItem(for: #selector(FileListViewController.openSelected(_:))))
        #expect(open.item.keyEquivalent == "o")
        #expect(open.item.keyEquivalentModifierMask == .command)
        let navigate = try #require(MainMenu.uiTestMenuItem(for: #selector(MainWindowController.syncOtherPane(_:))))
        #expect(navigate.ownerTitle == L10n.t("menu.view"))
        #expect(SettingsPages.extraPages.contains { $0 is ColorRulesSettingsPage })
    }
}
