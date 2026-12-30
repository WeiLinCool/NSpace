import AppKit
import Testing
@testable import NSpaceApp
@testable import RemoteLocations

private actor WindowProvider: RemoteProvider {
    enum Mode { case listing, timeout, unknown, cancelUnknown, refreshFailure }
    private let mode: Mode
    let sending = AsyncStream<Void>.makeStream()
    private(set) var connections = 0
    private(set) var anonymous = false
    private(set) var uploads = 0
    private(set) var lists = 0
    private var uploaded: RemotePath?

    init(_ mode: Mode) { self.mode = mode }
    func connect(_ settings: RemoteSettings) throws {
        connections += 1
        anonymous = settings.username.isEmpty && settings.password.isEmpty &&
            settings.token.isEmpty && settings.identityFile == nil
        if mode == .timeout && connections == 1 { throw RemoteError.timeout }
    }
    func disconnect() {}
    func list(_ path: RemotePath) throws -> [RemoteEntry] {
        lists += 1
        if mode == .refreshFailure && lists == 2 { throw RemoteError.network }
        if let uploaded { return [RemoteEntry(path: uploaded, isDirectory: false)] }
        return []
    }
    func upload(_ file: URL, to path: RemotePath) async throws {
        uploads += 1
        uploaded = path
        if mode == .cancelUnknown {
            sending.continuation.yield()
            do { try await Task.sleep(for: .seconds(5)) }
            catch { throw RemoteError.outcomeUnknown }
        }
        if mode == .unknown { throw RemoteError.outcomeUnknown }
    }
    func download(_ path: RemotePath, to directory: URL) async throws -> URL { throw RemoteError.unsupported }
}

extension RemoteTestUI {
    func settle() async throws {
        for _ in 0..<500 {
            if !browser.busy { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!browser.busy)
        try #require(!window.isVisible)
    }
    func connect() async throws {
        try send(button("connect"))
        try await settle()
    }
    func status() throws -> String { try field("status").stringValue }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct RemoteLocationsWindowControllerTests {
    @Test func timeoutRequiresReentryOrAnExplicitIdentityChange() async throws {
        for (kind, url) in [(RemoteKind.ftp, "ftp://fixture.invalid"), (.sftp, "sftp://fixture.invalid"),
                            (.webDAV, "https://fixture.invalid")] {
            let provider = WindowProvider(.timeout)
            let ui = try RemoteTestUI(provider: provider)
            defer { ui.close() }
            try ui.select(kind, url)
            try ui.field("user").stringValue = "account"
            if kind == .sftp {
                try ui.pick("chooseKey").finish(FileManager.default.temporaryDirectory.appendingPathComponent("key"))
            } else {
                try ui.field("password").stringValue = "example"
            }
            try await ui.connect()
            #expect(try ui.status() == L10n.remote("error.timeout"))
            #expect(try ui.field("user").stringValue.isEmpty)
            #expect(try ui.field("address").stringValue == url)
            if kind == .sftp {
                #expect(try !ui.button("clearKey").isEnabled)
            } else {
                #expect(try ui.field("password").stringValue.isEmpty)
            }
            try await ui.connect()
            #expect(await provider.connections == 1)
            #expect(try ui.status() == L10n.remote("error.invalidSettings"))
            try ui.field("user").stringValue = "account"
            try await ui.connect()
            #expect(await provider.connections == 1)
            let defaults = try ui.button("useDefaults")
            #expect(!defaults.isHiddenOrHasHiddenAncestor)
            try ui.send(defaults)
            try await ui.connect()
            #expect(await provider.connections == 2)
            #expect(await provider.anonymous)
            #expect(!ui.browser.isHidden)
        }
    }

    @Test func tokenCanBeReenteredButNotSilentlyDropped() async throws {
        let provider = WindowProvider(.timeout)
        let ui = try RemoteTestUI(provider: provider)
        defer { ui.close() }
        try ui.select(.webDAV, "https://fixture.invalid")
        try ui.field("token").stringValue = "example"
        try await ui.connect()
        #expect(try ui.field("token").stringValue.isEmpty)
        try await ui.connect()
        #expect(await provider.connections == 1)
        try ui.field("token").stringValue = "replacement"
        try await ui.connect()
        #expect(await provider.connections == 2)
        #expect(await !provider.anonymous)
        try ui.send(ui.button("disconnect"))
        #expect(try ui.field("token").stringValue.isEmpty)
        try await ui.connect()
        #expect(await provider.connections == 2)
        ui.close()
        #expect(try ui.field("address").stringValue.isEmpty)
        #expect(try ui.button("useDefaults").isHidden)
    }

    @Test func reentrantActionsAndStalePanelRepliesNeverStartWork() async throws {
        let provider = WindowProvider(.listing)
        let ui = try RemoteTestUI(provider: provider)
        defer { ui.close() }
        try ui.select(.ftp, "ftp://fixture.invalid")
        try await ui.connect()
        let first = try ui.pick("upload")
        #expect(ui.window.attachedSheet == nil)
        #expect(try !ui.button("upload").isEnabled)
        #expect(try !ui.button("disconnect").isEnabled)
        ui.browser.onUpload?()
        ui.browser.onMove?(.root, .refresh)
        #expect(ui.presented.count == 1)
        #expect(await provider.lists == 1)
        first.finish(nil)
        #expect(try ui.button("upload").isEnabled)
        let older = try ui.pick("upload")
        ui.close()
        try ui.select(.ftp, "ftp://other.invalid")
        try await ui.connect()
        let newer = try ui.pick("upload")
        older.finish(FileManager.default.temporaryDirectory)
        #expect(ui.browser.busy)
        newer.finish(nil)
        newer.finish(FileManager.default.temporaryDirectory)
        #expect(!ui.browser.busy)
        #expect(await provider.uploads == 0)
        #expect(try ui.status() == L10n.remote("count", 0))
    }

    @Test func unknownOutcomeAndRefreshFailureOfferOnlyListing() async throws {
        for mode in [WindowProvider.Mode.unknown, .cancelUnknown, .refreshFailure] {
            let provider = WindowProvider(mode)
            let ui = try RemoteTestUI(provider: provider)
            defer { ui.close() }
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("nspace-uitest-remote-controller-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("file")
            try Data([0, 255, 42]).write(to: file, options: .withoutOverwriting)
            try ui.select(.ftp, "ftp://fixture.invalid")
            try await ui.connect()
            let panel = try ui.pick("upload")
            panel.finish(file)
            panel.finish(file)
            if mode == .cancelUnknown {
                for await _ in provider.sending.stream { break }
                try ui.send(ui.button("cancel"))
            }
            try await ui.settle()
            let label = mode == .refreshFailure ? "uploadedRefreshFailed" : "error.outcomeUnknown"
            #expect(try ui.status() == L10n.remote(label))
            let retry = try ui.button("retry")
            #expect(retry.title == L10n.remote("refresh") && retry.isEnabled)
            let before = await provider.lists
            #expect(before == (mode == .refreshFailure ? 2 : 1))
            try ui.send(retry)
            try await ui.settle()
            #expect(await provider.lists == before + 1)
            #expect(await provider.uploads == 1)
            #expect(ui.presented.count == 1)
            #expect(ui.browser.listing?.entries.map(\.name) == ["file"])
            #expect(retry.isHidden)
        }
    }

    @Test func omittedItemsNeverAppearAsAnEmptyDirectory() async throws {
        let ui = try RemoteTestUI(provider: WindowProvider(.listing))
        defer { ui.close() }
        try ui.select(.cloudDrive)
        try ui.pick("chooseFolder").finish(FileManager.default.temporaryDirectory)
        try await ui.connect()
        let empty = try ui.field("empty")
        #expect(!empty.isHidden && empty.stringValue == L10n.remote("empty"))
        ui.browser.show(RemoteDirectory(path: .root, entries: [], omittedCount: 2), movement: .refresh)
        #expect(!empty.isHidden && empty.stringValue == L10n.remoteUI("noneDisplayable"))
        ui.browser.onInvalidPath?()
        #expect(try ui.status() == L10n.remoteUI("withOmissions", L10n.remote("error.invalidPath"), 2))
        ui.browser.show(RemoteDirectory(path: .root, entries: [], omittedCount: 0), movement: .refresh)
        #expect(empty.stringValue == L10n.remote("empty"))
    }
}
