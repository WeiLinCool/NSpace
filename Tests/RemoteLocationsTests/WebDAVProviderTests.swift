import Foundation
import Testing
@testable import RemoteLocations

/// A per-session URLProtocol, including the redirect target. No global registration,
/// real sockets, account data or shared credentials.
private final class DAVFixture: URLProtocol, @unchecked Sendable {
    static let base = "/root%20space/"
    static let nested = base + "%E8%B5%84%E6%96%99/"
    static let leaf = nested + "a%20%2B%25%23%3F.bin"
    static let payload = Data([0x00, 0x27, 0xF0, 0xCF, 0xFF])
    static let waiting = AsyncStream<Void>.makeStream()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.path(percentEncoded: true)
        let auth = request.value(forHTTPHeaderField: "Authorization")
        let basic = "Basic " + Data("user:fixture".utf8).base64EncodedString()
        guard url.host == "dav.invalid", url.scheme == "https", url.query == nil, url.fragment == nil,
              url.user == nil, url.password == nil, request.value(forHTTPHeaderField: "Cookie") == nil,
              auth == basic || auth == "Bearer fixture" else { return reply(401) }
        switch request.httpMethod {
        case "PROPFIND":
            guard let body = body(), String(decoding: body, as: UTF8.self).contains("resourcetype")
            else { return reply(400) }
            let depth = request.value(forHTTPHeaderField: "Depth")
            if path == Self.base && depth == "0" {
                return reply(207, Self.list(Self.response(Self.base, folder: true)))
            }
            guard depth == "1" else { return reply(400) }
            if path == Self.base {
                return reply(207, Self.list(Self.response(Self.base, folder: true)
                                           + Self.response(Self.nested, folder: true)))
            }
            if path == Self.nested {
                return reply(207, Self.list(Self.response("https://dav.invalid" + Self.leaf)
                                           + Self.response(Self.nested, folder: true)))
            }
            reply(404)
        case "GET":
            switch path {
            case Self.leaf: reply(200, Self.payload)
            case Self.base + "fail":
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            case Self.base + "partial":
                reply(200, Self.payload, declaredLength: 900)
            case Self.base + "wait":
                reply(200, Self.payload, finish: false)
                Self.waiting.continuation.yield(())
            case Self.base + "redirect":
                let target = URL(string: "https://other.invalid/steal")!
                let redirect = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                               headerFields: ["Location": target.absoluteString])!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
            default: reply(Int(url.lastPathComponent) ?? 404, Data("error text".utf8))
            }
        case "PUT":
            guard request.value(forHTTPHeaderField: "If-None-Match") == "*", body() == Self.payload
            else { return reply(400) }
            reply(path == Self.leaf ? 201 : 412)
        default: reply(405)
        }
    }

    private func body() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = [UInt8](repeating: 0, count: 1024)
        let n = stream.read(&bytes, maxLength: bytes.count)
        return n < 0 ? nil : Data(bytes.prefix(n))
    }

    private func reply(_ status: Int, _ bytes: Data = Data(), declaredLength: Int? = nil, finish: Bool = true) {
        let headers = ["Content-Length": String(declaredLength ?? bytes.count), "Set-Cookie": "attempt=1; Path=/"]
        let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        if !bytes.isEmpty { client?.urlProtocol(self, didLoad: bytes) }
        if finish { client?.urlProtocolDidFinishLoading(self) }
    }

    static func list(_ rows: String) -> Data {
        Data("<multistatus xmlns=\"DAV:\">\(rows)</multistatus>".utf8)
    }

    static func response(_ href: String, folder: Bool = false) -> String {
        """
        <response><href>\(href)</href>
        <propstat><prop><resourcetype>\(folder ? "<collection/>" : "")</resourcetype>
        <getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</getlastmodified>
        <getcontentlength>5</getcontentlength></prop><status>HTTP/1.1 200 OK</status></propstat>
        <propstat><prop><getcontentlength>123</getcontentlength></prop>
        <status>HTTP/1.1 404 Not Found</status></propstat></response>
        """
    }
}

@Suite struct WebDAVProviderTests {
    private let endpoint = URL(string: "https://dav.invalid/root%20space")!

    private func connected(bearer: Bool = false) async throws -> WebDAVProvider {
        let provider = WebDAVProvider(protocolClasses: [DAVFixture.self])
        let settings = try RemoteSettings(kind: .webDAV, endpoint: endpoint, username: bearer ? "" : "user",
                                          password: bearer ? "" : "fixture", token: bearer ? "fixture" : "")
        try await provider.connect(settings)
        return provider
    }

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-dav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func sessionNavigatesUsingTheProviderContract() async throws {
        #expect(RemoteProviderFactory.make(.webDAV) is WebDAVProvider)
        let session = RemoteSession(provider: WebDAVProvider(protocolClasses: [DAVFixture.self]))
        let settings = try RemoteSettings(kind: .webDAV, endpoint: endpoint, token: "fixture")
        let root = try await session.connect(settings)
        let child = try #require(root.entries.first)
        let listing = try await session.navigate(to: child.path)
        #expect(listing.entries.first?.name == "a +%#?.bin")
        await session.disconnect()
    }

    @Test func propfindAndGet() async throws {
        let provider = try await connected()
        let root = try await provider.list(.root)
        let folder = try #require(root.first)
        #expect(root.count == 1)
        #expect(folder.name == "资料" && folder.isDirectory)
        #expect(folder.size == nil)
        let children = try await provider.list(folder.path)
        let file = try #require(children.first)
        #expect(file.path == (try RemotePath("/资料/a +%#?.bin")))
        #expect(!file.isDirectory && file.size == 5)
        #expect(file.modified == Date(timeIntervalSince1970: 784111777))
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try await provider.download(file.path, to: dir)
        #expect(try Data(contentsOf: result) == DAVFixture.payload)
        try Data([3]).write(to: result)
        await #expect(throws: RemoteError.conflict) { try await provider.download(file.path, to: dir) }
        #expect(try Data(contentsOf: result) == Data([3]))
        await provider.disconnect()
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
    }

    @Test func putRequiresExclusiveCreation() async throws {
        let provider = try await connected(bearer: true)
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("input")
        try DAVFixture.payload.write(to: source)
        try await provider.upload(source, to: RemotePath("/资料/a +%#?.bin"))
        await #expect(throws: RemoteError.conflict) {
            try await provider.upload(source, to: RemotePath("existing"))
        }
        await #expect(throws: RemoteError.invalidPath) { try await provider.upload(dir, to: RemotePath("dir")) }
        #expect(try Data(contentsOf: source) == DAVFixture.payload)
        await provider.disconnect()
    }

    @Test func failuresAndRedirectsNeverCommit() async throws {
        let provider = try await connected()
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cases: [String: RemoteError] = ["401": .authentication, "403": .permissionDenied, "404": .notFound,
            "423": .busy, "500": .network, "fail": .timeout, "partial": .invalidResponse,
            "206": .invalidResponse, "redirect": .invalidResponse]
        for (name, failure) in cases {
            await #expect(throws: failure, "\(name)") { try await provider.download(RemotePath(name), to: dir) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        await provider.disconnect()
    }

    @Test(.timeLimit(.minutes(1))) func cancelDuringGet() async throws {
        let provider = try await connected()
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let task = Task { try await provider.download(RemotePath("wait"), to: dir) }
        for await _ in DAVFixture.waiting.stream { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        await provider.disconnect()
    }

    @Test func refusesInsecureOrAmbiguousAuth() async throws {
        let provider = WebDAVProvider(protocolClasses: [DAVFixture.self])
        let loopback = try #require(URL(string: "http://127.0.0.1:8000"))
        for settings in [
            try RemoteSettings(kind: .webDAV, endpoint: loopback, token: "fixture"),
            try RemoteSettings(kind: .webDAV, endpoint: endpoint, username: "user", token: "fixture"),
            try RemoteSettings(kind: .webDAV, endpoint: endpoint, username: "user:name"),
            try RemoteSettings(kind: .webDAV, endpoint: endpoint, token: "a b")
        ] {
            await #expect(throws: RemoteError.invalidSettings) { try await provider.connect(settings) }
        }
        await #expect(throws: RemoteError.authentication) {
            try await provider.connect(RemoteSettings(kind: .webDAV, endpoint: endpoint))
        }
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
    }

    @Test func untrustedXMLAndHrefs() throws {
        let base = try WebDAVPath(endpoint)
        let own = DAVFixture.response(DAVFixture.base, folder: true)
        let valid = DAVFixture.list(own + DAVFixture.response("child%20a"))
        #expect(try WebDAVListing(base, directory: .root).parse(valid).first?.name == "child a")
        for href in ["//other.invalid/x", "https://other.invalid/root%20space/f", "/root%20space/../f",
                     "/root%20space/%252E%252E", "/root%20space/a%2fb", "/root%20space/a%5Cb",
                     "/root%20space/a/b", "/root%20space2/f", "/root%20space/a?token=1",
                     "http://dav.invalid/root%20space/f", "https://dav.invalid:123/root%20space/f"] {
            let bytes = DAVFixture.list(own + DAVFixture.response(href))
            #expect(throws: RemoteError.invalidResponse, "\(href)") {
                try WebDAVListing(base, directory: .root).parse(bytes)
            }
        }
        for bytes in [Data("<invalid>".utf8), DAVFixture.list(own + own),
                      Data("<multistatus xmlns=\"other\">\(own)</multistatus>".utf8),
                      Data("<?xml version=\"1.0\" encoding=\"UTF-7\"?>".utf8) + valid,
                      DAVFixture.list(own + DAVFixture.response("bad<element/>child")),
                      Data("<!DOCTYPE x [<!ENTITY x 'test'>]>".utf8) + valid,
                      Data(repeating: 65, count: WebDAVListing.byteLimit + 1)] {
            #expect(throws: RemoteError.invalidResponse) { try WebDAVListing(base, directory: .root).parse(bytes) }
        }
    }

    @Test func prefixedPropertiesAndFailureOnDirectory() throws {
        let base = try WebDAVPath(endpoint)
        let data = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <d:multistatus xmlns:d="DAV:"><d:response><d:href>/root%20space/</d:href>
        <d:propstat><d:status>HTTP/1.1 200 OK</d:status>
        <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
        </d:response></d:multistatus>
        """.utf8)
        #expect(try WebDAVListing(base, directory: .root).parse(data).isEmpty)
        let denied = DAVFixture.list("""
            <response><href>/root%20space/</href><status>HTTP/1.1 403 Forbidden</status></response>
            """)
        #expect(throws: RemoteError.permissionDenied) {
            try WebDAVListing(base, directory: .root).parse(denied)
        }
    }
}
