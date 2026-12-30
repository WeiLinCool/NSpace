import Foundation

/// One signed session per window. Cancelling the window's task or disconnecting
/// cancels the same work, including a hash pass or a transfer between pages.
actor S3Provider: RemoteProvider {
    private let protocolClass: URLProtocol.Type?
    private var client: S3Client?
    private var cancel: (@Sendable () async -> Void)?

    init(protocolClass: URLProtocol.Type? = nil) {
        self.protocolClass = protocolClass
    }

    func connect(_ settings: RemoteSettings) async throws {
        guard client == nil, cancel == nil else { throw RemoteError.busy }
        client = try S3Client(endpoint: S3Endpoint(settings), protocolClass: protocolClass)
        do {
            // List at the configured prefix: a scoped user may lack HeadBucket.
            _ = try await run { try await $0.page(.root, limit: 1) }
        } catch {
            client = nil
            throw error
        }
    }

    func disconnect() async {
        client = nil
        await cancel?()
    }

    func list(_ directory: RemotePath) async throws -> [RemoteEntry] {
        try await run { try await $0.list(directory) }
    }

    func download(_ path: RemotePath, to directory: URL) async throws -> URL {
        try await run { client in
            try await RemoteLocalFiles.download(path, to: directory) { temporary in
                try await client.download(path, to: temporary)
            }
        }
    }

    func upload(_ file: URL, to destination: RemotePath) async throws {
        try await run { try await $0.upload(file, to: destination) }
    }

    private func run<T: Sendable>(_ operation: @Sendable @escaping (S3Client) async throws -> T) async throws -> T {
        guard let client else { throw RemoteError.notConnected }
        guard cancel == nil else { throw RemoteError.busy }
        guard !Task.isCancelled else { throw RemoteError.cancelled }
        let task = Task {
            try Task.checkCancellation()
            return try await operation(client)
        }
        cancel = { task.cancel(); _ = await task.result }
        defer { cancel = nil }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch RemoteError.outcomeUnknown {
            // A late cancellation cannot disprove an acknowledged remote write.
            throw RemoteError.outcomeUnknown
        } catch {
            if task.isCancelled || error is CancellationError { throw RemoteError.cancelled }
            if let remote = error as? RemoteError { throw remote }
            if let urlError = error as? URLError {
                switch urlError.code {
                case .cancelled: throw RemoteError.cancelled
                case .timedOut: throw RemoteError.timeout
                case .userAuthenticationRequired: throw RemoteError.authentication
                case .cannotWriteToFile, .cannotCreateFile: throw RemoteError.localIO
                default: throw RemoteError.network
                }
            }
            throw RemoteError.localIO
        }
    }
}

/// Do not replay any signed headers or request body, even for 307/308.
final class S3RedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class S3Client: Sendable {
    let endpoint: S3Endpoint
    let session: URLSession

    init(endpoint: S3Endpoint, protocolClass: URLProtocol.Type?) {
        self.endpoint = endpoint
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        if let protocolClass { config.protocolClasses = [protocolClass] }
        session = URLSession(configuration: config, delegate: S3RedirectPolicy(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func page(_ directory: RemotePath, limit: Int = 1000, matching: String? = nil,
              token: String? = nil) async throws -> S3Listing {
        let prefix = try endpoint.key(directory, directory: true)
        var query = ["list-type": "2", "delimiter": "/", "encoding-type": "url",
                     "prefix": matching ?? prefix, "max-keys": String(limit)]
        query["continuation-token"] = token
        let request = try endpoint.request("GET", query: query)
        let data = try await RemoteHTTPResponse.run(request, in: session, service: .s3)
        try Task.checkCancellation()
        return try S3Listing(data, directory: directory, prefix: prefix)
    }

    private struct ListingIdentity: Hashable {
        let path: RemotePath // RemotePath equality compares each component's original UTF-8 bytes.
        let isDirectory: Bool
    }

    func list(_ directory: RemotePath, checking destination: RemotePath? = nil) async throws -> [RemoteEntry] {
        let matching = try destination.map { try endpoint.key($0) }
        var result = [RemoteEntry]()
        var seen = [ListingIdentity: Int]()
        var tokens = Set<Data>()
        var token: String?
        repeat {
            let page = try await page(directory, matching: matching, token: token)
            var pageKeys = Set<ListingIdentity>()
            for entry in page.entries {
                if let destination {
                    // Either kind blocks creation, even when it first appears on a later page.
                    if entry.path == destination { throw RemoteError.conflict }
                    continue
                }
                let key = ListingIdentity(path: entry.path, isDirectory: entry.isDirectory)
                guard pageKeys.insert(key).inserted else { throw RemoteError.invalidResponse }
                if let index = seen[key] {
                    // Some services repeat a CommonPrefix at page boundaries. Object rows
                    // must be unique, and an overlap must not change the entry's metadata.
                    guard entry.isDirectory, result[index] == entry else {
                        throw RemoteError.invalidResponse
                    }
                } else {
                    seen[key] = result.count
                    result.append(entry)
                }
            }
            token = page.next
            if let token, !tokens.insert(Data(token.utf8)).inserted { throw RemoteError.invalidResponse }
        } while token != nil
        return result
    }

    func download(_ path: RemotePath, to temporary: URL) async throws {
        let request = try endpoint.request("GET", path: path)
        try await RemoteHTTPResponse.download(request, in: session, service: .s3, to: temporary)
    }

    func upload(_ file: URL, to destination: RemotePath) async throws {
        try RemoteLocalFiles.validateUpload(file)
        // Freeze the selected bytes before the first network suspension, even for direct callers.
        try await S3Transfer.withSnapshot(of: file) { snapshot, digest in
            // Check both objects and virtual directories. The conditional PUT closes the object race.
            _ = try await list(destination.parent, checking: destination)
            let request = try endpoint.request("PUT", path: destination, payload: digest,
                                               headers: ["if-none-match": "*", "content-type": "application/octet-stream"])
            _ = try await RemoteHTTPResponse.run(request, in: session, service: .s3, upload: snapshot)
        }
    }
}
