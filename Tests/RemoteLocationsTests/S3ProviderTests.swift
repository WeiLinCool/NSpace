import Foundation
import Testing
@testable import RemoteLocations

/// Every request, even a malformed or redirected one, is handled in-process.
/// Routing only by request content keeps tests independent of execution order.
private final class S3Fixture: URLProtocol, @unchecked Sendable {
    static let pending = AsyncStream<Void>.makeStream()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "store.invalid",
              !url.absoluteString.contains("fixture-"),
              request.value(forHTTPHeaderField: "x-amz-security-token") == "fixture-token",
              let auth = request.value(forHTTPHeaderField: "Authorization"),
              auth.hasPrefix("AWS4-HMAC-SHA256 Credential=fixture-id/"),
              auth.contains("/local-1/s3/aws4_request") else { return reply(500) }
        if request.httpMethod == "PUT" {
            guard request.value(forHTTPHeaderField: "If-None-Match") == "*",
                  auth.contains(";if-none-match;") else { return reply(400) }
            let payload = request.value(forHTTPHeaderField: "x-amz-content-sha256")
            if url.path == "/bucket/base/zero" {
                return reply(payload == S3Signature.emptyHash ? 200 : 400)
            }
            guard payload == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" else {
                return reply(400)
            }
            switch url.path(percentEncoded: true) {
            case "/bucket/base/%E4%B8%AD%E6%96%87/%23%3F%20%2B%25.txt": return reply(200)
            case "/bucket/base/raced": return reply(412)
            default: return reply(500)
            }
        }
        guard request.httpMethod == "GET" else { return reply(500) }
        switch url.path(percentEncoded: true) {
        case "/bucket":
            let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            func query(_ name: String) -> String? { parts?.queryItems?.first { $0.name == name }?.value }
            guard query("list-type") == "2", query("delimiter") == "/", query("encoding-type") == "url" else {
                return reply(400)
            }
            switch query("prefix") {
            case "base/" where query("max-keys") == "1": return list("")
            case "base/":
                if query("continuation-token") == nil {
                    return list("""
                    <Contents><Key>base%2F</Key><Size>0</Size></Contents>
                    <CommonPrefixes><Prefix>base%2F%E4%B8%AD%E6%96%87%2F</Prefix></CommonPrefixes>
                    """, next: "x+/=%2F&amp;")
                }
                guard url.query(percentEncoded: true)?.hasPrefix("continuation-token=x%2B%2F%3D%252F%26&") == true else {
                    return reply(400)
                }
                return list("""
                <CommonPrefixes><Prefix>base%2F%E4%B8%AD%E6%96%87%2F</Prefix></CommonPrefixes>
                <Contents><Key>base%2Fa%2Bb%20%25%23%3F.txt</Key><Size>3</Size>
                <LastModified>2026-01-02T03:04:05.000Z</LastModified></Contents>
                """)
            case "base/中文/": return list("<Contents><Key>base/中文/empty</Key><Size>0</Size></Contents>")
            case "base/loop/": return list("", next: "duplicate")
            case "base/ambiguous/":
                return list("""
                <Contents><Key>base/ambiguous/item</Key></Contents>
                <CommonPrefixes><Prefix>base/ambiguous/item/</Prefix></CommonPrefixes>
                """)
            case "base/exists": return list("<Contents><Key>base/exists</Key><Size>0</Size></Contents>")
            case "base/folder": return list("<CommonPrefixes><Prefix>base/folder/</Prefix></CommonPrefixes>")
            case "base/中文/#? +%.txt", "base/raced", "base/zero": return list("")
            default: return reply(400)
            }
        case "/bucket/base/a%2Bb%20%25%23%3F.txt": return reply(200, "abc")
        case "/bucket/base/zero": return reply(200)
        case "/bucket/base/missing": return reply(404, "<Error><Code>NoSuchKey</Code></Error>")
        case "/bucket/base/partial": return reply(206, "partial")
        case "/bucket/base/hold":
            Self.pending.continuation.yield(())
        case "/bad-auth":
            return reply(403, "<Error><Code>SignatureDoesNotMatch</Code><Message>fixture-secret</Message></Error>")
        case "/denied": return reply(403, "<Error><Code>AccessDenied</Code></Error>")
        case "/timeout": client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
        case "/redirect": return reply(307, "wrong endpoint")
        default: reply(500)
        }
    }

    private func list(_ rows: String, next: String? = nil) {
        let token = next.map { "<NextContinuationToken>\($0)</NextContinuationToken>" } ?? ""
        reply(200, """
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        <IsTruncated>\(next != nil)</IsTruncated>\(rows)\(token)<EncodingType>url</EncodingType>
        </ListBucketResult>
        """)
    }

    private func reply(_ status: Int, _ body: String = "") {
        let data = Data(body.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite struct S3ProviderTests {
    private func settings(_ bucket: String = "bucket") throws -> RemoteSettings {
        let url = try #require(URL(string: "https://store.invalid/base/"))
        return try RemoteSettings(kind: .s3, endpoint: url, username: "fixture-id", password: "fixture-secret",
                                  token: "fixture-token", bucket: bucket, region: "local-1")
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nspace-uitest-s3-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func sessionListsAllPagesAndRejectsTokenCycles() async throws {
        let provider = S3Provider(protocolClass: S3Fixture.self)
        let session = RemoteSession(provider: provider)
        let root = try await session.connect(settings())
        #expect(root.entries.map(\.name) == ["中文", "a+b %#?.txt"])
        #expect(root.entries.first?.isDirectory == true)
        #expect(root.entries.last?.size == 3)
        #expect(root.entries.last?.modified != nil)
        let sub = try await session.navigate(to: RemotePath("中文"))
        #expect(sub.entries.first?.path.path == "/中文/empty")
        #expect(sub.entries.first?.size == 0)
        await #expect(throws: RemoteError.invalidResponse) { try await provider.list(RemotePath("loop")) }
        let both = try await session.navigate(to: RemotePath("ambiguous"))
        #expect(both.entries.map(\.name) == ["item", "item"])
        #expect(both.entries.map(\.isDirectory) == [true, false])
        await session.disconnect()
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
    }

    @Test func downloadNeverReplacesOrPublishesFailures() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = S3Provider(protocolClass: S3Fixture.self)
        try await provider.connect(settings())
        let path = try RemotePath("a+b %#?.txt")
        let url = try await provider.download(path, to: dir)
        #expect(url.lastPathComponent == path.name)
        #expect(try Data(contentsOf: url) == Data("abc".utf8))
        try Data("local".utf8).write(to: url)
        await #expect(throws: RemoteError.conflict) { try await provider.download(path, to: dir) }
        #expect(try Data(contentsOf: url) == Data("local".utf8))
        await #expect(throws: RemoteError.notFound) { try await provider.download(RemotePath("missing"), to: dir) }
        await #expect(throws: RemoteError.invalidResponse) {
            try await provider.download(RemotePath("partial"), to: dir)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
        await provider.disconnect()
    }

    @Test func uploadSignsSnapshotAndRefusesExistingObjectsFoldersAndRaces() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("upload")
        try Data("abc".utf8).write(to: file)
        let provider = S3Provider(protocolClass: S3Fixture.self)
        try await provider.connect(settings())
        try await provider.upload(file, to: RemotePath("中文/#? +%.txt"))
        for name in ["exists", "folder", "raced"] {
            await #expect(throws: RemoteError.conflict) { try await provider.upload(file, to: RemotePath(name)) }
        }
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        await #expect(throws: RemoteError.invalidPath) { try await provider.upload(link, to: RemotePath("link")) }
        #expect(try Data(contentsOf: file) == Data("abc".utf8))
        await provider.disconnect()
    }

    @Test func emptyObjectTransfersAreValid() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("empty")
        try Data().write(to: file)
        let provider = S3Provider(protocolClass: S3Fixture.self)
        try await provider.connect(settings())
        let path = try RemotePath("zero")
        try await provider.upload(file, to: path)
        let downloaded = try await provider.download(path, to: dir)
        #expect(try Data(contentsOf: downloaded).isEmpty)
        await provider.disconnect()
    }

    @Test func uploadSnapshotIsStableAndCleanedAfterFailure() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("source")
        let bytes = Data(repeating: 0x58, count: 1024 * 1024 + 1)
        try bytes.write(to: file)
        var staging: URL?
        do {
            try await S3Transfer.withSnapshot(of: file) { snapshot, _ in
                staging = snapshot.deletingLastPathComponent()
                try Data("changed".utf8).write(to: file, options: .atomic)
                let matches = try Data(contentsOf: snapshot) == bytes
                #expect(matches)
                throw RemoteError.timeout
            }
        } catch RemoteError.timeout {}
        let path = try #require(staging)
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }

    @Test func failuresAreSanitizedAndCanReconnect() async throws {
        let provider = S3Provider(protocolClass: S3Fixture.self)
        let errors: [(String, RemoteError)] = [("bad-auth", .authentication), ("denied", .permissionDenied),
                                                ("timeout", .timeout), ("redirect", .invalidSettings)]
        for (bucket, expected) in errors {
            await #expect(throws: expected) { try await provider.connect(settings(bucket)) }
            await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
        }
        try await provider.connect(settings())
        await provider.disconnect()
    }

    @Test func neverForwardsSignedRequestOnRedirect() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let signed = try S3Endpoint(settings()).request("PUT", path: RemotePath("test"))
        let task = session.dataTask(with: signed) // never resumed
        let other = try #require(URL(string: "https://other.invalid/"))
        var proposed = signed
        proposed.url = other
        let origin = try #require(signed.url)
        let redirect = try #require(HTTPURLResponse(url: origin, statusCode: 307,
                                                  httpVersion: nil, headerFields: ["Location": other.absoluteString]))
        let policy: any URLSessionTaskDelegate = S3RedirectPolicy()
        let blocked: Bool = await withCheckedContinuation { result in
            policy.urlSession!(session, task: task, willPerformHTTPRedirection: redirect, newRequest: proposed) {
                result.resume(returning: $0 == nil)
            }
        }
        #expect(blocked)
    }

    @Test(.timeLimit(.minutes(1))) func cancellationRemovesStagedDownload() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = S3Provider(protocolClass: S3Fixture.self)
        try await provider.connect(settings())
        let task = Task { try await provider.download(RemotePath("hold"), to: dir) }
        for await _ in S3Fixture.pending.stream { break }
        task.cancel()
        await #expect(throws: RemoteError.cancelled) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        await provider.disconnect()
    }
}
