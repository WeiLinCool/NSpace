import Foundation

/// Endpoint and DAV:href use URL syntax. RemotePath holds *decoded* file names.
/// Never resolve a server URL as a request URL or normalize away dot components.
struct WebDAVPath: Sendable {
    private let origin: URLComponents
    private let base: [String]

    init(_ endpoint: URL) throws {
        guard let parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw RemoteError.invalidSettings
        }
        origin = parts
        base = try Self.decode(parts.percentEncodedPath)
    }

    func url(_ path: RemotePath, collection: Bool) throws -> URL {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let components = try (base + path.components).map { name in
            try RemotePath.validateComponent(name)
            guard let encoded = name.addingPercentEncoding(withAllowedCharacters: safe) else {
                throw RemoteError.invalidPath
            }
            return encoded
        }
        var parts = origin
        parts.percentEncodedPath = "/" + components.joined(separator: "/")
            + (collection && !components.isEmpty ? "/" : "")
        guard let url = parts.url else { throw RemoteError.invalidPath }
        return url
    }

    /// A depth-one response may only name the requested directory or its direct children.
    func member(_ href: String, in directory: RemotePath) throws -> RemotePath {
        guard !href.isEmpty, !href.hasPrefix("//"), !href.contains("\\"),
              let parts = URLComponents(string: href, encodingInvalidCharacters: false),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { throw RemoteError.invalidResponse }
        if parts.scheme != nil || parts.host != nil {
            let defaultPort = origin.scheme?.lowercased() == "https" ? 443 : 80
            guard parts.scheme?.lowercased() == origin.scheme?.lowercased(),
                  parts.host?.lowercased() == origin.host?.lowercased(),
                  (parts.port ?? defaultPort) == (origin.port ?? defaultPort)
            else { throw RemoteError.invalidResponse }
        }

        let parent = base + directory.components
        guard var names = try? Self.decode(parts.percentEncodedPath) else { throw RemoteError.invalidResponse }
        if parts.scheme == nil && !parts.percentEncodedPath.hasPrefix("/") { names = parent + names }
        guard (parent.count...parent.count + 1).contains(names.count),
              zip(names, parent).allSatisfy({ $0.utf8.elementsEqual($1.utf8) })
        else { throw RemoteError.invalidResponse }
        return names.count == parent.count ? directory : try directory.appending(names[parent.count])
    }

    private static func decode(_ path: String) throws -> [String] {
        if path.isEmpty || path == "/" { return [] }
        var pieces = path.split(separator: "/", omittingEmptySubsequences: false)
        if path.hasPrefix("/") { pieces.removeFirst() }
        if path.hasSuffix("/") { pieces.removeLast() }
        return try pieces.map {
            guard let name = $0.removingPercentEncoding else { throw RemoteError.invalidPath }
            try RemotePath.validateComponent(name)
            return name
        }
    }
}
