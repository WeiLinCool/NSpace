import Foundation
import NSpaceContracts
import Synchronization
import Testing
@testable import RemoteLocations

/// An object and a CommonPrefix may appear in either order, including on different pages.
private final class NamespaceFixture: URLProtocol, @unchecked Sendable {
    struct Replacement {
        let selected: URL
        var sent: Data?
    }
    static let replacement = Mutex<Replacement?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "namespace.invalid",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return reply(400) }
        if request.httpMethod == "PUT" {
            guard url.path == "/bucket/bytes/swap", request.value(forHTTPHeaderField: "If-None-Match") == "*",
                  let data = payload() else { return reply(400) }
            Self.replacement.withLock { $0?.sent = data }
            return reply(200)
        }
        guard request.httpMethod == "GET" else { return reply(405) }
        if parts.query == nil {
            switch parts.percentEncodedPath {
            case "/bucket/sub": return reply(200, "OBJ")
            case "/bucket/sub/child": return reply(200, "child")
            case "/bucket/other": return reply(200, "ok")
            default: return reply(404)
            }
        }
        func value(_ name: String) -> String? { parts.queryItems?.first { $0.name == name }?.value }
        guard parts.path == "/bucket", value("delimiter") == "/" else { return reply(400) }
        let token = value("continuation-token")
        switch value("prefix") {
        case "" where value("max-keys") == "1": list("")
        case "" where token == nil:
            list("""
            <Contents><Key>sub</Key><Size>3</Size></Contents>
            <Contents><Key>other</Key><Size>2</Size></Contents>
            <CommonPrefixes><Prefix>first%2F</Prefix></CommonPrefixes>
            """, next: "p2")
        case "" where token == "p2":
            list("""
            <CommonPrefixes><Prefix>sub%2F</Prefix></CommonPrefixes>
            <Contents><Key>first</Key><Size>0</Size></Contents>
            <CommonPrefixes><Prefix>first%2F</Prefix></CommonPrefixes>
            """)
        case "sub/": list("<Contents><Key>sub%2Fchild</Key><Size>5</Size></Contents>")
        case "sub" where token == nil: list("<Contents><Key>subtle</Key></Contents>", next: "more")
        case "sub" where token == "more": list("<CommonPrefixes><Prefix>sub%2F</Prefix></CommonPrefixes>")
        case "spellings/":
            list("""
            <Contents><Key>spellings/%C3%A9</Key></Contents>
            <Contents><Key>spellings/e%CC%81</Key></Contents>
            <CommonPrefixes><Prefix>spellings/%C3%A9/</Prefix></CommonPrefixes>
            <CommonPrefixes><Prefix>spellings/e%CC%81/</Prefix></CommonPrefixes>
            """)
        case "bad/" where token == nil: list("<Contents><Key>bad/file</Key><Size>3</Size></Contents>", next: "p2")
        case "bad/" where token == "p2": list("<Contents><Key>bad/%66ile</Key><Size>8</Size></Contents>")
        case "twice/":
            list("<Contents><Key>twice/x</Key></Contents><Contents><Key>twice/x</Key></Contents>")
        case "prefix/" where token == nil: list("<CommonPrefixes><Prefix>prefix/x/</Prefix></CommonPrefixes>", next: "p2")
        case "prefix/" where token == "p2":
            list(String(repeating: "<CommonPrefixes><Prefix>prefix/x/</Prefix></CommonPrefixes>", count: 2))
        case "bytes/": list("")
        case "bytes/swap":
            guard let source = Self.replacement.withLock({ $0?.selected }) else { return reply(400) }
            do { try Data("12345678".utf8).write(to: source, options: .atomic) }
            catch { return reply(500) }
            list("")
        default: reply(400)
        }
    }

    private func payload() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = [UInt8](repeating: 0, count: 16)
        var data = Data()
        while data.count < 16 {
            let count = stream.read(&bytes, maxLength: bytes.count)
            if count == 0 { return data }
            guard count > 0 else { return nil }
            data.append(contentsOf: bytes.prefix(count))
        }
        return nil
    }

    private func list(_ rows: String, next: String? = nil) {
        let token = next.map { "<NextContinuationToken>\($0)</NextContinuationToken>" } ?? ""
        reply(200, """
        <ListBucketResult><IsTruncated>\(next != nil)</IsTruncated>\(rows)\(token)
        <EncodingType>url</EncodingType></ListBucketResult>
        """)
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

@Suite struct S3NamespaceTests {
    private func settings(_ prefix: String = "") throws -> RemoteSettings {
        try RemoteSettings(kind: .s3, endpoint: #require(URL(string: "https://namespace.invalid/" + prefix)),
                           username: "fixture", password: "mock", bucket: "bucket")
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nspace-uitest-keys-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func execute(_ transfer: RemoteTransferNode.Transfer, in session: RemoteSession) async throws -> OperationReceipt {
        let node = RemoteTransferNode(session: session, transfer: transfer)
        let context = NodeContext(operationID: UUID(), report: { _ in }, resolveConflicts: { _ in nil })
        return try await node.execute(node.spec, context: context)
    }

    @Test func browseAndDownloadObjectAndPrefixAcrossPages() async throws {
        let provider = S3Provider(protocolClass: NamespaceFixture.self)
        let session = RemoteSession(provider: provider)
        let root = try await session.connect(settings())
        #expect(root.entries.map(\.name) == ["first", "sub", "first", "other", "sub"])
        #expect(root.entries.map(\.isDirectory) == [true, true, false, false, false])
        let folder = try #require(root.entries.first { $0.name == "sub" && $0.isDirectory })
        let file = try #require(root.entries.first { $0.name == "sub" && !$0.isDirectory })
        let other = try #require(root.entries.first { $0.name == "other" })
        #expect(file.path == folder.path && file.size == 3 && folder.size == nil)
        let dir = try self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        await #expect(throws: RemoteError.invalidPath) { try await execute(.download(folder, to: dir), in: session) }
        for (entry, value) in [(file, "OBJ"), (other, "ok")] {
            let receipt = try await execute(.download(entry, to: dir), in: session)
            #expect(receipt.bytesDone == value.utf8.count)
            #expect(try Data(contentsOf: dir.appendingPathComponent(entry.name)) == Data(value.utf8))
        }
        let local = dir.appendingPathComponent("sub")
        await #expect(throws: RemoteError.conflict) { try await execute(.upload(local, to: .root), in: session) }
        await #expect(throws: RemoteError.conflict) { try await provider.upload(local, to: file.path) }
        let nested = try await session.navigate(to: folder.path)
        let child = try #require(nested.entries.first)
        #expect(child.path.path == "/sub/child")
        _ = try await execute(.download(child, to: dir), in: session)
        #expect(try Data(contentsOf: dir.appendingPathComponent("child")) == Data("child".utf8))
        #expect(try await session.navigate(to: .root) == root)
        await session.disconnect()
    }

    @Test func rawSpellingsRemainDistinctButDuplicateObjectsInvalidateTheList() async throws {
        let session = RemoteSession(provider: S3Provider(protocolClass: NamespaceFixture.self))
        _ = try await session.connect(settings())
        let spellings = try await session.navigate(to: RemotePath("spellings"))
        #expect(spellings.entries.count == 4)
        for directory in [true, false] {
            let rows = spellings.entries.filter { $0.isDirectory == directory }
            #expect(Set(rows.map { Data($0.name.utf8) }) == [Data([0xc3, 0xa9]), Data([0x65, 0xcc, 0x81])])
        }
        for name in ["bad", "twice", "prefix"] {
            await #expect(throws: RemoteError.invalidResponse) { try await session.navigate(to: RemotePath(name)) }
            #expect(await session.current == spellings)
        }
        await session.disconnect()
    }

    @Test func replacingSourceDuringPreflightDoesNotChangePayloadOrReceipt() async throws {
        let provider = S3Provider(protocolClass: NamespaceFixture.self)
        let session = RemoteSession(provider: provider)
        _ = try await session.connect(settings("bytes/"))
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("swap")
        let bytes = Data("abc".utf8)
        defer { NamespaceFixture.replacement.withLock { $0 = nil } }
        for throughSession in [false, true] {
            try bytes.write(to: source)
            NamespaceFixture.replacement.withLock { $0 = .init(selected: source) }
            if throughSession {
                let receipt = try await execute(.upload(source, to: .root), in: session)
                #expect(receipt.filesDone == 1 && receipt.bytesDone == 3)
            } else {
                try await provider.upload(source, to: RemotePath("swap"))
            }
            #expect(try Data(contentsOf: source) == Data("12345678".utf8))
            let sent = NamespaceFixture.replacement.withLock { $0?.sent }
            #expect(sent == bytes)
        }
        await session.disconnect()
    }
}
