import AppKit
import Synchronization
import Testing
@testable import NSpaceApp
@testable import RemoteLocations

/// Reject any unexpected target, including a double-escaped percent sign.
/// Each session supplies this transport explicitly. No global URLProtocol registration.
private final class RemoteBrowserHTTP: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return reply(400) }
        switch url.host {
        case "s3.invalid":
            let key = "中文/a b/"
            let prefix = parts.queryItems?.first { $0.name == "prefix" }?.value
            if request.httpMethod == "PUT" {
                guard parts.path == "/bucket/" + key + "source",
                      request.value(forHTTPHeaderField: "If-None-Match") == "*" else { return reply(400) }
                return reply(200)
            }
            if parts.query == nil {
                return parts.path == "/bucket/" + key + "sub" ? reply(200, "ok") : reply(404)
            }
            guard parts.path == "/bucket" else { return reply(400) }
            let rows: String
            switch prefix {
            case key:
                rows = """
                <CommonPrefixes><Prefix>\(key)sub/</Prefix></CommonPrefixes>
                <Contents><Key>\(key)sub</Key><Size>2</Size></Contents>
                """
            case key + "source", key + "sub/": rows = ""
            case key + "retry/": return reply(503, "<Error><Code>SlowDown</Code></Error>")
            default: return reply(400)
            }
            reply(200, "<ListBucketResult><IsTruncated>false</IsTruncated>\(rows)</ListBucketResult>")
        case "dav.invalid":
            let base = "/资料#备份/"
            if request.httpMethod == "GET" {
                return parts.path == base + "sub" ? reply(200, "ok") : reply(404)
            }
            if parts.path == base + "retry/" { return reply(503) }
            guard request.httpMethod == "PROPFIND", parts.path == base else { return reply(400) }
            let path = parts.percentEncodedPath
            func row(_ href: String, collection: Bool) -> String {
                """
                <response><href>\(href)</href><propstat><prop>
                <resourcetype>\(collection ? "<collection/>" : "")</resourcetype>
                </prop><status>HTTP/1.1 200 OK</status></propstat></response>
                """
            }
            let child = request.value(forHTTPHeaderField: "Depth") == "1" ? row(path + "sub", collection: false) : ""
            reply(207, "<multistatus xmlns=\"DAV:\">\(row(path, collection: true))\(child)</multistatus>")
        default: reply(400)
        }
    }

    private func reply(_ status: Int, _ body: String = "") {
        let data = Data(body.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Suite struct RemoteBrowserViewTests {
    @Test func ftpReportsTheConfirmedNameEvenIfRefreshFails() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-ftp-ui-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source")
        try Data([1, 2, 3]).write(to: source, options: .withoutOverwriting)
        for failRefresh in [false, true] {
            let sent = Mutex(0)
            let provider = FTPProvider { settings in
                var wire = try FTPWireClient(settings)
                wire.store.connect = { _ in BrowserFTPStream { count in sent.withLock { $0 += count } } }
                wire.send = { request, _ in
                    guard case let .list(path) = request, path.path == "/中文/a b/资料#备份" else {
                        throw RemoteError.invalidPath
                    }
                    if sent.withLock({ $0 == 0 }) { return Data() }
                    if failRefresh { throw RemoteError.network }
                    return Data("type=file;size=3; source.1\r\n".utf8)
                }
                return wire
            }
            let ui = try RemoteTestUI(provider: provider)
            defer { ui.close() }
            try ui.select(.ftp, "ftp://fixture.invalid/中文/a%20b/资料%23备份/")
            try await ui.connect()
            try ui.pick("upload").finish(source)
            try await ui.settle()
            let key = failRefresh ? "uploadedAsRefreshFailed" : "uploadedAs"
            #expect(try ui.status() == L10n.remoteUI(key, "source.1"))
            if failRefresh {
                let refresh = try ui.button("retry")
                #expect(refresh.title == L10n.remote("refresh"))
                try ui.send(refresh)
                try await ui.settle()
            } else {
                #expect(ui.browser.listing?.entries.map(\.name) == ["source.1"])
            }
            #expect(sent.withLock { $0 } == 3)
            #expect(ui.presented.count == 1)
        }
    }

    @Test func browsingAndTransferUseTheSameDecodedRoot() async throws {
        for kind in [RemoteKind.s3, .webDAV] {
            let provider: any RemoteProvider
            let url: String
            if kind == .s3 {
                provider = S3Provider(protocolClass: RemoteBrowserHTTP.self)
                url = "https://s3.invalid/中文/a%20b"
            } else {
                provider = WebDAVProvider(protocolClasses: [RemoteBrowserHTTP.self])
                url = "https://dav.invalid/资料%23备份/"
            }
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("nspace-uitest-browser-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let ui = try RemoteTestUI(provider: provider)
            defer { ui.close() }
            try ui.select(kind, url)
            try await ui.connect()
            let listing = try #require(ui.browser.listing)
            let scroll = try #require(ui.browser.subviews.compactMap { $0 as? NSScrollView }.first)
            let table = try #require(scroll.documentView as? NSTableView)
            let download = try ui.button("download")
            if kind == .s3 {
                #expect(listing.entries.map(\.isDirectory) == [true, false])
                #expect(listing.entries.map(\.name) == ["sub", "sub"])
                table.selectRowIndexes([0], byExtendingSelection: false)
                #expect(!download.isEnabled)
            }
            let file = try #require(listing.entries.firstIndex { !$0.isDirectory })
            table.selectRowIndexes([file], byExtendingSelection: false)
            try ui.send(ui.button("refresh"))
            try await ui.settle()
            #expect(table.selectedRow == file && download.isEnabled)
            let cancelled = try ui.pick("download")
            cancelled.finish(nil)
            #expect(!ui.browser.busy && table.selectedRow == file)
            let panel = try ui.pick("download")
            guard case let .download(item) = panel.selection else {
                Issue.record("Wrong selection mode")
                return
            }
            #expect(!item.isDirectory && item.name == "sub")
            panel.finish(dir)
            try await ui.settle()
            let data = try Data(contentsOf: dir.appendingPathComponent("sub"))
            #expect(data == Data("ok".utf8))
            if kind == .s3 {
                let source = dir.appendingPathComponent("source")
                try data.write(to: source, options: .withoutOverwriting)
                try ui.pick("upload").finish(source)
                try await ui.settle()
                #expect(try ui.status() == L10n.remote("uploaded"))
                #expect(table.selectedRow == file && download.isEnabled)
            }
            ui.browser.onMove?(try RemotePath("retry"), .visit)
            try await ui.settle()
            #expect(try ui.status() == L10n.remote("error.network"))
            #expect(try ui.button("retry").isEnabled)
            #expect(ui.browser.listing == listing && table.selectedRow == file)
            if kind == .s3 {
                ui.browser.onMove?(try RemotePath("sub"), .visit)
                try await ui.settle()
                #expect(ui.browser.listing?.path.path == "/sub")
                try ui.send(ui.button("back"))
                try await ui.settle()
                #expect(table.selectedRow == 0 && !download.isEnabled)
            }
        }
    }
}

/// Check both the decoded working directory and the final name chosen by STOU.
private final class BrowserFTPStream: FTPProtectedStream {
    private let sent: (Int) -> Void
    private var control: BrowserFTPStream?
    private var reply = ""

    init(sent: @escaping (Int) -> Void) { self.sent = sent }
    func ready() {}
    func cancel() {}
    func passive(port: UInt16) -> any FTPProtectedStream {
        let stream = BrowserFTPStream(sent: sent)
        stream.control = self
        return stream
    }
    func send(_ bytes: Data) throws {
        if control != nil { sent(bytes.count); return }
        switch String(decoding: bytes, as: UTF8.self) {
        case "USER anonymous\r\n": reply = "230 OK"
        case "PBSZ 0\r\n", "PROT P\r\n", "TYPE I\r\n": reply = "200 OK"
        case "CWD /中文/a b/资料#备份\r\n": reply = "250 OK"
        case "EPSV\r\n": reply = "229 (|||42000|)"
        case "STOU source\r\n": reply = "150 FILE: source.1"
        default: throw RemoteError.invalidResponse
        }
    }
    func receive() throws -> Data {
        guard !reply.isEmpty else { throw RemoteError.network }
        defer { reply = "" }
        return Data((reply + "\r\n").utf8)
    }
    func finish() { control?.reply = "226 complete" }
}
