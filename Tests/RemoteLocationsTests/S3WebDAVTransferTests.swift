import Foundation
import Synchronization
import Testing
@testable import RemoteLocations

/// Per-session transport. The routes also intercept unexpected requests and redirects.
private final class TransferFixture: URLProtocol, @unchecked Sendable {
    static let bytes = Data([0, 255, 38, 228, 65])
    static let part = Data(repeating: 77, count: 256 * 1024)
    static let errorXML = Data("<Error><Code>AccessDenied</Code></Error>".utf8)
    static let held = Mutex<Set<String>>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host, ["s3.invalid", "dav.invalid"].contains(host),
              request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { return reply(400) }
        if request.httpMethod == "PROPFIND" {
            let xml = """
            <multistatus xmlns="DAV:"><response><href>/</href><propstat>
            <prop><resourcetype><collection/></resourcetype></prop>
            <status>HTTP/1.1 200 OK</status></propstat></response></multistatus>
            """
            return reply(207, Data(xml.utf8))
        }
        if url.query != nil, host == "s3.invalid", request.httpMethod == "GET" {
            let xml = "<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>"
            return reply(200, Data(xml.utf8))
        }
        let name = url.lastPathComponent
        if request.httpMethod == "PUT" {
            let half = name == "putInFlight"
            let payload = name == "empty" ? Data() : Self.bytes
            guard request.value(forHTTPHeaderField: "If-None-Match") == "*",
                  body(prefixOnly: half) == (half ? payload.prefix(2) : payload) else { return reply(400) }
            switch name {
            case "putInFlight", "putAck", "putBufferedAck":
                if !half {
                    var headers = ["Content-Length": "5"]
                    if name == "putAck" { headers["Content-Type"] = "text/plain" }
                    reply(host == "dav.invalid" ? 201 : 200, Data("OK".utf8), headers, finish: false)
                }
                Self.held.withLock { _ = $0.insert(host + name) }
                return
            case "timeoutAfterAck":
                reply(host == "dav.invalid" ? 201 : 200, Data("OK".utf8),
                      ["Content-Length": "5", "Content-Type": "text/plain"], finish: false)
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            case "empty": return reply(204)
            case "created": return reply(201, host == "dav.invalid" ? Data("Created".utf8) : Data())
            case "denied":
                let dav = Data("<d:error xmlns:d=\"DAV:\"><d:need-privileges/></d:error>".utf8)
                return reply(host == "s3.invalid" ? 200 : 201, host == "s3.invalid" ? Self.errorXML : dav,
                             ["Content-Type": "application/xml"])
            case "race": return reply(412, Self.errorXML)
            case "partial": return reply(host == "dav.invalid" ? 201 : 200, Data("OK".utf8), ["Content-Length": "5"])
            default: break
            }
        } else if request.httpMethod != "GET" { return reply(405) }

        switch name {
        case "full": reply(200, Self.bytes, ["Content-Encoding": "Identity"])
        case "stream": reply(200, Self.bytes, ["Content-Encoding": "identity"], includeLength: false)
        case "badLength": reply(200, Self.bytes, ["Content-Length": "-1"])
        case "empty": reply(200)
        case "xmlFile": reply(200, Self.errorXML, ["Content-Type": "application/xml"])
        case "range": reply(200, Self.bytes.prefix(2), ["Content-Range": "bytes 0-1/5"])
        case "short": reply(200, Self.bytes.prefix(2), ["Content-Encoding": "identity", "Content-Length": "5"])
        case "over": reply(200, Self.bytes, ["Content-Encoding": "IDENTITY", "Content-Length": "2"])
        case "stall": reply(200, Self.part, ["Content-Length": "524288"], finish: false)
        case "lost":
            let bytes = request.httpMethod == "PUT" ? Self.bytes : Self.part
            reply(200, bytes, ["Content-Length": String(bytes.count * 2)], finish: false)
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case "missing": reply(404)
        case "unavailable": reply(503)
        case "overload": reply(503, Data("<Error><Code>SlowDown</Code></Error>".utf8))
        default: reply(400)
        }
    }

    private func body(prefixOnly: Bool) -> Data? {
        let limit = prefixOnly ? 2 : Self.bytes.count + 1
        if let body = request.httpBody { return body.prefix(limit) }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: limit)
        var result = Data()
        while result.count < limit {
            let count = stream.read(&buffer, maxLength: limit - result.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }

    private func reply(_ code: Int, _ data: Data = Data(), _ headers: [String: String] = [:],
                       includeLength: Bool = true, finish: Bool = true) {
        var fields = headers
        if includeLength && fields["Content-Length"] == nil { fields["Content-Length"] = String(data.count) }
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1",
                                       headerFields: fields)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data.prefix(2)) }
        if data.count > 2 { client?.urlProtocol(self, didLoad: data.dropFirst(2)) }
        if finish { client?.urlProtocolDidFinishLoading(self) }
    }
}

@Suite struct S3WebDAVTransferTests {
    private func provider(_ kind: RemoteKind) async throws -> any RemoteProvider {
        let endpoint = try #require(URL(string: kind == .s3 ? "https://s3.invalid/" : "https://dav.invalid/"))
        let provider: any RemoteProvider
        let settings: RemoteSettings
        if kind == .s3 {
            provider = S3Provider(protocolClass: TransferFixture.self)
            settings = try RemoteSettings(kind: kind, endpoint: endpoint, username: "fixture", password: "mock",
                                          bucket: "bucket")
        } else {
            provider = WebDAVProvider(protocolClasses: [TransferFixture.self])
            settings = try RemoteSettings(kind: kind, endpoint: endpoint)
        }
        try await provider.connect(settings)
        return provider
    }

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nspace-uitest-http-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    @Test(arguments: [RemoteKind.s3, .webDAV])
    func onlyCompleteFilesArePublished(_ kind: RemoteKind) async throws {
        let service = try await provider(kind)
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, error) in [("range", RemoteError.invalidResponse), ("short", .invalidResponse),
                              ("over", .invalidResponse), ("badLength", .invalidResponse),
                              ("lost", .network), ("missing", .notFound), ("unavailable", .network),
                              ("overload", .network)] {
            await #expect(throws: error, "\(name)") {
                try await service.download(RemotePath(name), to: dir)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        }
        for (name, bytes) in [("full", TransferFixture.bytes), ("stream", TransferFixture.bytes),
                              ("empty", Data()), ("xmlFile", TransferFixture.errorXML)] {
            let file = try await service.download(RemotePath(name), to: dir)
            #expect(try Data(contentsOf: file) == bytes)
            await #expect(throws: RemoteError.conflict) { try await service.download(RemotePath(name), to: dir) }
            #expect(try Data(contentsOf: file) == bytes)
        }
        await service.disconnect()
    }

    @Test(arguments: [RemoteKind.s3, .webDAV])
    func cancelledGetDiscardsOwnedPartialFile(_ kind: RemoteKind) async throws {
        let service = try await provider(kind)
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let job = Task { try await service.download(RemotePath("stall"), to: dir) }
        defer { job.cancel() }
        // Observe only our private destination. Wait for bytes on disk, not just the response headers.
        var staged = false
        for _ in 0..<200 {
            let children = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            if let stage = children.first(where: { $0.lastPathComponent.hasPrefix(".nspace-download-") }),
               let bytes = try? Data(contentsOf: stage.appendingPathComponent("payload")), bytes == TransferFixture.part {
                staged = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(staged)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("stall").path))
        job.cancel()
        do { _ = try await job.value; Issue.record("Cancelled download returned success") }
        catch { #expect(error is CancellationError || error as? RemoteError == .cancelled) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        let next = try await service.download(RemotePath("full"), to: dir)
        #expect(try Data(contentsOf: next) == TransferFixture.bytes)
        await service.disconnect()
    }

    @Test(arguments: [RemoteKind.s3, .webDAV])
    func conditionalPutRequiresCompleteSuccess(_ kind: RemoteKind) async throws {
        let service = try await provider(kind)
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("input")
        try TransferFixture.bytes.write(to: source)
        for name in ["partial", "short", "range", "over", "lost", "timeoutAfterAck"] {
            await #expect(throws: RemoteError.outcomeUnknown, "\(name)") {
                try await service.upload(source, to: RemotePath(name))
            }
        }
        let denied: RemoteError = kind == .s3 ? .permissionDenied : .invalidResponse
        await #expect(throws: denied) { try await service.upload(source, to: RemotePath("denied")) }
        await #expect(throws: RemoteError.conflict) { try await service.upload(source, to: RemotePath("race")) }
        await #expect(throws: RemoteError.network) { try await service.upload(source, to: RemotePath("unavailable")) }
        try await service.upload(source, to: RemotePath("created"))
        try Data().write(to: source)
        try await service.upload(source, to: RemotePath("empty"))
        await service.disconnect()
    }

    @Test(arguments: [RemoteKind.s3, .webDAV])
    func cancelDuringPutAndAfterResponseHeaders(_ kind: RemoteKind) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("input")
        try TransferFixture.bytes.write(to: source)
        let service = try await provider(kind)
        let beforeDispatch = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await service.upload(source, to: RemotePath("created"))
        }
        do { try await beforeDispatch.value; Issue.record("Pre-cancelled PUT returned success") }
        catch { #expect(error is CancellationError || error as? RemoteError == .cancelled) }
        for name in ["putInFlight", "putAck", "putBufferedAck"] {
            let key = (kind == .s3 ? "s3.invalid" : "dav.invalid") + name
            let finished = Mutex(false)
            let job = Task {
                defer { finished.withLock { $0 = true } }
                try await service.upload(source, to: RemotePath(name))
            }
            defer { job.cancel() }
            for _ in 0..<200 {
                if TransferFixture.held.withLock({ $0.contains(key) }) || finished.withLock({ $0 }) { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            try await Task.sleep(for: .milliseconds(20))
            #expect(TransferFixture.held.withLock { $0.remove(key) } != nil)
            #expect(!finished.withLock { $0 })
            job.cancel()
            await #expect(throws: RemoteError.outcomeUnknown) { try await job.value }
            #expect(try Data(contentsOf: source) == TransferFixture.bytes)
        }
        try await service.upload(source, to: RemotePath("created"))
        await service.disconnect()
    }
}
