import CryptoKit
import Foundation

/// Path-style S3. The endpoint's path is the root *inside* the bucket.
/// Keep keys decoded until constructing the final URL. SigV4 signs those exact bytes.
struct S3Endpoint: Sendable {
    let settings: RemoteSettings
    private let base: URLComponents
    private let prefix: String

    init(_ settings: RemoteSettings) throws {
        func identifier(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || $0 == 45 || $0 == 95 || $0 == 46
            }
        }
        guard settings.kind == .s3, identifier(settings.region), identifier(settings.bucket),
              !settings.bucket.hasPrefix("."), !settings.bucket.hasSuffix("."),
              identifier(settings.username), !settings.password.isEmpty,
              settings.token.utf8.allSatisfy({ (33...126).contains($0) }),
              var parts = URLComponents(url: settings.endpoint, resolvingAgainstBaseURL: false) else {
            throw RemoteError.invalidSettings
        }

        let segments = try parts.percentEncodedPath.split(separator: "/").map { segment in
            guard let value = segment.removingPercentEncoding else { throw RemoteError.invalidPath }
            try RemotePath.validateComponent(value)
            return value
        }
        prefix = segments.isEmpty ? "" : segments.joined(separator: "/") + "/"
        guard prefix.utf8.count < 1024 else { throw RemoteError.invalidPath }
        parts.percentEncodedPath = "/" + settings.bucket
        base = parts
        self.settings = settings
    }

    func key(_ path: RemotePath, directory: Bool = false) throws -> String {
        guard directory || !path.isRoot else { throw RemoteError.invalidPath }
        let value = prefix + path.components.joined(separator: "/") + (directory && !path.isRoot ? "/" : "")
        guard value.utf8.count <= 1024 else { throw RemoteError.invalidPath }
        return value
    }

    func request(_ method: String, path: RemotePath? = nil, query: [String: String] = [:],
                 payload: String = S3Signature.emptyHash, headers: [String: String] = [:]) throws -> URLRequest {
        var parts = base
        if let path {
            let segments = try key(path).components(separatedBy: "/")
            parts.percentEncodedPath += "/" + segments.map(Self.encode).joined(separator: "/")
        }
        if !query.isEmpty {
            parts.percentEncodedQuery = query.map { Self.encode($0.key) + "=" + Self.encode($0.value) }
                .sorted().joined(separator: "&")
        }
        return try S3Signature.request(method, parts: parts, settings: settings, payload: payload, headers: headers)
    }

    /// RFC 3986 unreserved bytes only, including in query values (space is %20, never +).
    private static func encode(_ value: String) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var bytes = [UInt8]()
        for byte in value.utf8 {
            switch byte {
            case 48...57, 65...90, 97...122, 45, 46, 95, 126: bytes.append(byte)
            default: bytes += [37, hex[Int(byte >> 4)], hex[Int(byte & 15)]]
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// AWS Signature Version 4, authorization header variant (never a pre-signed URL).
enum S3Signature {
    static let emptyHash = hex(SHA256.hash(data: Data()))

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func request(_ method: String, parts: URLComponents, settings: RemoteSettings,
                        payload: String = emptyHash, headers: [String: String] = [:],
                        date: Date = Date()) throws -> URLRequest {
        guard let url = parts.url, var host = parts.encodedHost?.lowercased() else {
            throw RemoteError.invalidSettings
        }
        if let port = parts.port, port != (parts.scheme?.lowercased() == "https" ? 443 : 80) {
            host += ":\(port)"
        }
        let timestamp = date.ISO8601Format().filter { $0 != "-" && $0 != ":" }
        let day = String(timestamp.prefix(8))
        let scope = "\(day)/\(settings.region)/s3/aws4_request"
        var fields = headers
        fields["host"] = host
        fields["x-amz-content-sha256"] = payload
        fields["x-amz-date"] = timestamp
        if !settings.token.isEmpty { fields["x-amz-security-token"] = settings.token }
        let sorted = fields.sorted { $0.key < $1.key }
        let signed = sorted.map(\.key).joined(separator: ";")
        let canonicalHeaders = sorted.map { "\($0.key):\($0.value)\n" }.joined()
        let canonical = [method, parts.percentEncodedPath, parts.percentEncodedQuery ?? "",
                         canonicalHeaders, signed, payload].joined(separator: "\n")
        let digest = hex(SHA256.hash(data: Data(canonical.utf8)))
        let message = "AWS4-HMAC-SHA256\n\(timestamp)\n\(scope)\n\(digest)"

        var key = SymmetricKey(data: Data(("AWS4" + settings.password).utf8))
        for part in [day, settings.region, "s3", "aws4_request"] {
            let mac = HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: key)
            key = SymmetricKey(data: Data(mac))
        }
        let signature = hex(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key))
        var result = URLRequest(url: url)
        result.httpMethod = method
        for (name, value) in fields { result.setValue(value, forHTTPHeaderField: name) }
        result.setValue("AWS4-HMAC-SHA256 Credential=\(settings.username)/\(scope), " +
                        "SignedHeaders=\(signed), Signature=\(signature)", forHTTPHeaderField: "Authorization")
        result.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return result
    }
}
