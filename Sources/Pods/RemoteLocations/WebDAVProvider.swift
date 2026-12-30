import Darwin
import Foundation

/// WebDAV over HTTPS (anonymous, Basic or Bearer). HTTP is limited by RemoteSettings
/// to loopback and is never used with credentials. Credentials live only in this session.
actor WebDAVProvider: RemoteProvider {
    private struct Connection: Sendable, CustomReflectable {
        let session: URLSession
        let path: WebDAVPath
        let authorization: String?
        var customMirror: Mirror { Mirror(self, children: [:]) }

        func request(_ method: String, _ target: RemotePath) throws -> URLRequest {
            let listing = method == "PROPFIND"
            guard listing || !target.isRoot else { throw RemoteError.invalidPath }
            var result = URLRequest(url: try path.url(target, collection: listing))
            result.httpMethod = method
            result.setValue(authorization, forHTTPHeaderField: "Authorization")
            result.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            return result
        }
    }

    private let protocolClasses: [AnyClass]
    private var connection: Connection?
    private var connecting: URLSession?

    init(protocolClasses: [AnyClass] = []) { self.protocolClasses = protocolClasses }

    private static func authorization(_ settings: RemoteSettings) throws -> String? {
        let user = settings.username
        let token = settings.token
        if user.isEmpty && settings.password.isEmpty && token.isEmpty { return nil }
        guard settings.endpoint.scheme?.lowercased() == "https" else { throw RemoteError.invalidSettings }
        if !token.isEmpty {
            guard user.isEmpty, settings.password.isEmpty,
                  token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw RemoteError.invalidSettings }
            return "Bearer " + token
        }
        guard !user.isEmpty, !user.utf8.contains(58) else { throw RemoteError.invalidSettings }
        return "Basic " + Data((user + ":" + settings.password).utf8).base64EncodedString()
    }

    func connect(_ settings: RemoteSettings) async throws {
        disconnect()
        try Task.checkCancellation()
        guard settings.kind == .webDAV else { throw RemoteError.invalidSettings }
        let path = try WebDAVPath(settings.endpoint)
        let authorization = try Self.authorization(settings)
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        if !protocolClasses.isEmpty { config.protocolClasses = protocolClasses }
        let session = URLSession(configuration: config)
        let pending = Connection(session: session, path: path, authorization: authorization)
        connecting = session
        defer { if connecting === session { connecting = nil } }
        do {
            _ = try await Self.properties(.root, depth: 0, via: pending)
            try Task.checkCancellation()
            guard connecting === session else { throw CancellationError() }
            connection = pending
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    func disconnect() {
        connecting?.invalidateAndCancel()
        connecting = nil
        connection?.session.invalidateAndCancel()
        connection = nil
    }

    func list(_ directory: RemotePath) async throws -> [RemoteEntry] {
        guard let connection else { throw RemoteError.notConnected }
        return try await Self.properties(directory, depth: 1, via: connection)
    }

    private static func properties(_ directory: RemotePath, depth: Int, via connection: Connection) async throws -> [RemoteEntry] {
        var request = try connection.request("PROPFIND", directory)
        request.setValue(String(depth), forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getcontentlength/>
            <D:getlastmodified/></D:prop></D:propfind>
            """.utf8)
        let data = try await RemoteHTTPResponse.run(request, in: connection.session, service: .webDAV)
        return try WebDAVListing(connection.path, directory: directory).parse(data)
    }

    func download(_ path: RemotePath, to directory: URL) async throws -> URL {
        guard let connection else { throw RemoteError.notConnected }
        let request = try connection.request("GET", path)
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        return try await RemoteLocalFiles.download(path, to: directory) { temporary in
            try await RemoteHTTPResponse.download(request, in: connection.session, service: .webDAV, to: temporary)
        }
    }

    func upload(_ file: URL, to destination: RemotePath) async throws {
        guard let connection else { throw RemoteError.notConnected }
        try Task.checkCancellation()
        var request = try connection.request("PUT", destination)
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        // URLSession reopens a file URL asynchronously. Snapshot a no-follow source once,
        // under coordination, to prevent a path swap and avoid buffering whole files in RAM.
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        try RemoteLocalFiles.validateUpload(file)
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-dav-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(staging.path, 0o700) == 0 else { throw RemoteError.localIO }
        let snapshot = staging.appendingPathComponent("payload", isDirectory: false)
        defer { unlink(snapshot.path); rmdir(staging.path) }
        try await CloudDriveIO().reading(file) {
            try CloudDriveIO.copy(file.path, to: CloudDriveIO.output(snapshot.path))
        }
        guard self.connection?.session === connection.session else { throw CancellationError() }
        _ = try await RemoteHTTPResponse.run(request, in: connection.session, service: .webDAV, upload: snapshot)
    }
}
