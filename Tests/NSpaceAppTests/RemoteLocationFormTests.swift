import AppKit
import Testing
@testable import NSpaceApp
@testable import RemoteLocations

/// Drive the real controls without showing the window or instantiating an open panel.
@MainActor
final class RemoteTestPanel: RemoteOpenPanel {
    var sheetParent: NSWindow? { nil }
    private(set) var selection: RemoteSelection?
    private var reply: ((URL?) -> Void)?

    func choose(_ selection: RemoteSelection, in window: NSWindow,
                completion: @escaping @MainActor (URL?) -> Void) {
        self.selection = selection
        reply = completion
    }

    // Keep the reply to simulate duplicate and out-of-order completions.
    func finish(_ url: URL?) { reply?(url) }
}

@MainActor
struct RemoteTestUI {
    private final class Panels { var all: [RemoteTestPanel] = [] }
    private let panels: Panels
    var presented: [RemoteTestPanel] { panels.all }
    let controller: RemoteLocationsWindowController
    let window: NSWindow
    let form: RemoteLocationForm
    let browser: RemoteBrowserView

    init(provider: (any RemoteProvider)? = nil) throws {
        _ = NSApplication.shared
        let queue = Panels()
        panels = queue
        controller = RemoteLocationsWindowController(makePanel: {
            let panel = RemoteTestPanel()
            queue.all.append(panel)
            return panel
        }, makeSession: { _ in
            // Never let a test contact an endpoint if a guard unexpectedly fails.
            RemoteSession(provider: provider ?? CloudDriveProvider())
        })
        window = try #require(controller.window)
        let root = try #require(window.contentView)
        form = try #require(root.subviews.compactMap { $0 as? RemoteLocationForm }.first)
        browser = try #require(root.subviews.compactMap { $0 as? RemoteBrowserView }.first)
        root.layoutSubtreeIfNeeded()
        try #require(!window.isVisible)
    }

    func control<T: NSView>(_ id: String, as: T.Type) throws -> T {
        func find(_ view: NSView) -> T? {
            if view.identifier?.rawValue == "remote." + id { return view as? T }
            for subview in view.subviews {
                if let item = find(subview) { return item }
            }
            return nil
        }
        let root = try #require(window.contentView)
        return try #require(find(root), "Missing remote control \(id)")
    }

    func field(_ id: String) throws -> NSTextField { try control(id, as: NSTextField.self) }
    func button(_ id: String) throws -> NSButton { try control(id, as: NSButton.self) }

    func send(_ button: NSControl) throws {
        let action = try #require(button.action)
        try #require(button.isEnabled)
        try #require(button.sendAction(action, to: button.target))
    }

    func select(_ kind: RemoteKind, _ address: String = "") throws {
        let popup = try control("service", as: NSPopUpButton.self)
        popup.selectItem(withTitle: L10n.remote("kind." + kind.rawValue))
        try send(popup)
        if kind != .cloudDrive { try field("address").stringValue = address }
        if kind == .s3 {
            try field("bucket").stringValue = "bucket"
            try field("accessKey").stringValue = "id"
            try field("password").stringValue = "example"
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func pick(_ name: String) throws -> RemoteTestPanel {
        let count = presented.count
        try send(button(name))
        try #require(presented.count == count + 1)
        return try #require(presented.last)
    }

    func close() {
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
    }
}

@MainActor
@Suite struct RemoteLocationFormTests {
    @Test func mixedUnicodeAndEscapesReachTheExactProviderPath() throws {
        let ui = try RemoteTestUI()
        defer { ui.close() }
        let cases = [
            ("/中文/a%20b", "/中文/a b"),
            ("/资料%23备份/", "/资料#备份"),
            ("/a%20b/汉 字/%E4%BA%AC%3F", "/a b/汉 字/京?"),
            ("/资料/a%2520b", "/资料/a%20b"),
            ("/a%2Bb/中文/%25", "/a+b/中文/%")
        ]
        let file = try RemotePath("/item#1")
        for (kind, scheme) in [(RemoteKind.ftp, "ftp"), (.sftp, "sftp"), (.s3, "https"), (.webDAV, "https")] {
            for (source, expected) in cases {
                try ui.select(kind, "\(scheme)://fixture.invalid:1234" + source)
                let settings = try ui.form.settings()
                #expect(settings.kind == kind && settings.endpoint.port == 1234)
                #expect(settings.endpoint.path == expected)
                let target = expected + "/item#1"
                switch kind {
                case .ftp:
                    let curl = try FTPCurl(settings: settings)
                    let path = try curl.base.appending(file.name)
                    let args = try curl.arguments(.download(path, .nullDevice))
                    let url = try #require(args.last.flatMap(URL.init(string:)))
                    #expect(url.path == "/" + target)
                case .sftp:
                    let wire = try SFTPWire(settings)
                    #expect(wire.arguments.contains("1234"))
                    let (_, base) = try settings.ftpAddress(for: .sftp)
                    #expect(try base.appending(file.name).path == target)
                case .webDAV:
                    let path = try WebDAVPath(settings.endpoint)
                    let url = try path.url(file, collection: false)
                    #expect(url.path == target)
                    #expect(try path.member(url.absoluteString, in: .root) == file)
                case .s3:
                    let s3 = try S3Endpoint(settings)
                    #expect(try s3.key(file) == String(target.dropFirst()))
                    #expect(try s3.request("PUT", path: file).url?.path == "/bucket" + target)
                case .cloudDrive: Issue.record("Unexpected service")
                }
            }
        }
    }

    @Test func invalidPathsAndCredentialsStayRejected() throws {
        let ui = try RemoteTestUI()
        defer { ui.close() }
        for (kind, scheme) in [(RemoteKind.ftp, "ftp"), (.sftp, "sftp"), (.s3, "https"), (.webDAV, "https")] {
            for path in ["%2F", "%5C", "%252f", "%2e%2e", ".%2E", "%252e%252e", "%00", "%0A",
                         "x//y", "a?query", "a#fragment", "a\\b", "%", "%A", "%xx", "%ff"] {
                try ui.select(kind, "\(scheme)://fixture.invalid/中文/" + path)
                #expect(throws: RemoteError.self) { try ui.form.settings() }
            }
            try ui.select(kind, "\(scheme)://user:pw@fixture.invalid/中文/a%20b")
            #expect(throws: RemoteError.self) { try ui.form.settings() }
            #expect(try ui.field("address").stringValue.isEmpty)
        }
    }

    @Test func invalidLoginCombinationsFailBeforeSubmitting() throws {
        let ui = try RemoteTestUI()
        defer { ui.close() }
        try ui.select(.ftp, "ftp://fixture.invalid")
        try ui.field("user").stringValue = "bad:name"
        #expect(throws: RemoteError.invalidSettings) { try ui.form.settings() }
        try ui.select(.sftp, "sftp://fixture.invalid")
        let key = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-key-\(UUID())%file", isDirectory: false)
        try ui.pick("chooseKey").finish(key)
        #expect(throws: RemoteError.invalidSettings) { try ui.form.settings() }
        #expect(try ui.button("clearKey").isEnabled)
        try ui.select(.webDAV, "https://fixture.invalid")
        try ui.field("user").stringValue = "account"
        try ui.field("token").stringValue = "example"
        #expect(throws: RemoteError.invalidSettings) { try ui.form.settings() }
        for field in ["bucket", "region", "accessKey", "password"] {
            try ui.select(.s3, "https://fixture.invalid")
            try ui.field(field).stringValue = ""
            #expect(throws: RemoteError.invalidSettings) { try ui.form.settings() }
        }
    }

    @Test func folderURLIsNotInterpretedAsServerText() async throws {
        let ui = try RemoteTestUI()
        defer { ui.close() }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-form-\(UUID())-资料%23 备份", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try ui.select(.cloudDrive)
        try ui.pick("chooseFolder").finish(folder)
        let settings = try ui.form.settings()
        #expect(settings.endpoint == folder && settings.kind == .cloudDrive)
        let cloud = CloudDriveProvider()
        try await cloud.connect(settings)
        await cloud.disconnect()
    }

    @Test func staleSelectionsCannotChangeAnotherServiceOrReopenedWindow() throws {
        let ui = try RemoteTestUI()
        defer { ui.close() }
        let dir = FileManager.default.temporaryDirectory
        let old = dir.appendingPathComponent("old", isDirectory: true)
        let fresh = dir.appendingPathComponent("new", isDirectory: true)
        try ui.select(.cloudDrive)
        let first = try ui.pick("chooseFolder")
        #expect(try !ui.button("connect").isEnabled)
        #expect(try !ui.button("chooseFolder").isEnabled)
        ui.close()
        let next = try ui.pick("chooseFolder")
        first.finish(old)
        #expect(try !ui.button("connect").isEnabled)
        next.finish(fresh)
        first.finish(old)
        next.finish(nil)
        #expect(try ui.form.settings().endpoint == fresh)
        try ui.pick("chooseFolder").finish(nil)
        #expect(try ui.form.settings().endpoint == fresh)
        try ui.select(.sftp, "sftp://fixture.invalid")
        let key = try ui.pick("chooseKey")
        try ui.select(.webDAV, "https://fixture.invalid")
        key.finish(old)
        #expect(try ui.form.settings().identityFile == nil)
        try ui.select(.sftp, "sftp://fixture.invalid")
        #expect(try !ui.button("clearKey").isEnabled)
    }

    @Test func longIdentityLeavesClearButtonHittable() throws {
        let ui = try RemoteTestUI()
        defer { ui.close() }
        try ui.select(.sftp, "sftp://fixture.invalid")
        let name = String(repeating: "x", count: 180)
        let key = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: false)
        try ui.pick("chooseKey").finish(key)
        let root = try #require(ui.window.contentView)
        let clear = try ui.button("clearKey")
        let choose = try ui.button("chooseKey")
        for width in [680, 800, 1200] {
            ui.window.setContentSize(NSSize(width: width, height: 560))
            root.layoutSubtreeIfNeeded()
            let point = clear.convert(NSPoint(x: clear.bounds.midX, y: clear.bounds.midY), to: root)
            #expect(clear.frame.width >= clear.intrinsicContentSize.width)
            #expect(clear.isEnabled && root.hitTest(point) === clear)
            #expect(choose.toolTip == name && choose.frame.width > 0)
        }
        try ui.send(clear)
        #expect(!clear.isEnabled && choose.toolTip == nil)
        #expect(try ui.form.settings().identityFile == nil)
    }
}
