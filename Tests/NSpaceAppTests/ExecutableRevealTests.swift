import AppKit
import Testing
import UniformTypeIdentifiers
@testable import NSpaceApp

@Test func windowsExecutableHasExplicitRevealOnlyClaim() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appendingPathComponent("Support/Info.plist"))
    let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    let types = try #require(plist["CFBundleDocumentTypes"] as? [[String: Any]])
    // macOS 对 EXE 不会沿用 public.item 的声明，必须匹配具体类型。
    let exe = try #require(UTType(filenameExtension: "exe"))
    let claims = types.filter { entry in
        (entry["LSItemContentTypes"] as? [String])?.contains(exe.identifier) == true
    }
    #expect(!claims.isEmpty)
    for entry in claims {
        #expect(entry["CFBundleTypeRole"] as? String == "Viewer")
        #expect(entry["LSHandlerRank"] as? String == "None")
    }
}

@MainActor
@Test func revealWindowsInstallerSelectsFileInParent() async throws {
    _ = NSApplication.shared
    let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    // 用空文件测试定位，不启动或下载任何程序。
    let installer = directory.appendingPathComponent("测试包 1.4.1_windows_x64.exe")
    try Data().write(to: installer)
    try Data().write(to: installer.appendingPathExtension("blockmap"))
    let pane = PaneViewController(directory: directory)
    defer { pane.suspendPane() }
    _ = pane.view
    pane.setViewMode(.list)
    pane.reveal(installer)
    let deadline = ContinuousClock.now + .seconds(3)
    while pane.activeTab.model.isLoading && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(pane.activeTab.browser.current.standardizedFileURL == directory.standardizedFileURL)
    #expect(pane.activeTab.listVC.selectedURLs.map { $0.lastPathComponent } == [installer.lastPathComponent])
}
