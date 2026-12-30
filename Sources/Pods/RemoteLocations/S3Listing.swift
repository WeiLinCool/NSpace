import Foundation

/// ListObjectsV2 with delimiter=/ and encoding-type=url. Tokens are opaque,
/// not keys: XML-unescape them but do not percent-decode them.
struct S3Listing {
    let entries: [RemoteEntry]
    let next: String?

    init(_ data: Data, directory: RemotePath, prefix: String) throws {
        let xml = try S3XML(data)
        guard xml.root == "ListBucketResult",
              let truncated = xml.fields["IsTruncated"], ["true", "false"].contains(truncated),
              xml.fields["EncodingType"].map({ $0 == "url" }) ?? true else {
            throw RemoteError.invalidResponse
        }
        if truncated == "true" {
            guard let token = xml.fields["NextContinuationToken"], !token.isEmpty,
                  token.utf8.count <= 8192 else { throw RemoteError.invalidResponse }
            next = token
        } else {
            next = nil
        }

        entries = try xml.rows.compactMap { row in
            try Task.checkCancellation()
            guard let raw = row["Key"] ?? row["Prefix"],
                  let key = xml.fields["EncodingType"] == "url" ? raw.removingPercentEncoding : raw,
                  key.utf8.count <= 1024, key.utf8.starts(with: prefix.utf8) else {
                throw RemoteError.invalidResponse
            }
            let bytes = key.utf8.dropFirst(prefix.utf8.count)
            if bytes.isEmpty { return nil } // the directory's own zero-length marker
            let folder = bytes.last == 47
            guard folder || row["Prefix"] == nil else { throw RemoteError.invalidResponse }
            let name = String(decoding: bytes.dropLast(folder ? 1 : 0), as: UTF8.self)
            guard !name.utf8.contains(47), let path = try? directory.appending(name) else {
                throw RemoteError.invalidResponse
            }
            let size = row["Size"].flatMap(Int64.init)
            if row["Size"] != nil && (size ?? -1) < 0 { throw RemoteError.invalidResponse }
            let modified = row["LastModified"].flatMap {
                (try? Date($0, strategy: .iso8601.time(includingFractionalSeconds: true))) ??
                    (try? Date($0, strategy: .iso8601))
            }
            return RemoteEntry(path: path, isDirectory: folder, size: size, modified: modified)
        }
    }
}

/// Retain only the S3 fields we use. No DTD, external resolution, or server-provided
/// text in error messages (Error responses may echo credentials and signed headers).
private final class S3XML: NSObject, XMLParserDelegate {
    private(set) var root: String?
    private(set) var fields = [String: String]()
    private(set) var rows = [[String: String]]()
    private var stack = [String]()
    private var row = [String: String]()
    private var value = ""

    init(_ data: Data) throws {
        super.init()
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil,
              data.range(of: Data("<!DOCTYPE".utf8)) == nil else { throw RemoteError.invalidResponse }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        guard parser.parse(), parser.parserError == nil, root != nil, stack.isEmpty else {
            throw RemoteError.invalidResponse
        }
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard stack.count < 32, !Task.isCancelled else { parser.abortParsing(); return }
        if let parent = stack.last, ["Key", "Prefix", "IsTruncated", "NextContinuationToken",
                                     "EncodingType", "Size", "LastModified"].contains(parent) {
            parser.abortParsing()
            return
        }
        if stack.isEmpty { root = element }
        stack.append(element)
        value = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { value += string }
    func parser(_ parser: XMLParser, foundCDATA data: Data) { value += String(decoding: data, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?,
                qualifiedName: String?) {
        guard stack.popLast() == element else { parser.abortParsing(); return }
        if stack.count == 1 {
            if element == "Contents" || element == "CommonPrefixes" {
                guard (row["Key"] != nil) == (element == "Contents"),
                      (row["Prefix"] != nil) == (element == "CommonPrefixes"),
                      rows.count < 1000 else { parser.abortParsing(); return }
                rows.append(row)
                row = [:]
            } else if ["IsTruncated", "EncodingType", "NextContinuationToken", "Code"].contains(element) {
                if fields.updateValue(value, forKey: element) != nil { parser.abortParsing() }
            }
        } else if stack.count == 2, stack.last == "Contents" || stack.last == "CommonPrefixes" {
            if ["Key", "Prefix", "Size", "LastModified"].contains(element),
               row.updateValue(value, forKey: element) != nil { parser.abortParsing() }
        }
        value = ""
    }
}

enum S3Failure {
    static func response(_ status: Int, body: Data) -> RemoteError {
        if (300...399).contains(status) { return .invalidSettings }
        if status == 409 || status == 412 { return .conflict }
        if status == 503 { return .network } // Includes SlowDown from an overloaded endpoint.
        if let xml = try? S3XML(body), xml.root == "Error" {
            switch xml.fields["Code"] {
            case "InvalidAccessKeyId", "SignatureDoesNotMatch", "ExpiredToken", "InvalidToken",
                 "RequestTimeTooSkewed", "InvalidSecurity": return .authentication
            case "AuthorizationHeaderMalformed", "IncorrectEndpoint", "InvalidBucketName": return .invalidSettings
            case "NoSuchBucket", "NoSuchKey": return .notFound
            case "AccessDenied": return .permissionDenied
            case "PreconditionFailed", "ConditionalRequestConflict": return .conflict
            case "RequestTimeout": return .timeout
            case "SlowDown": return .busy
            default: break
            }
        }
        switch status {
        case 400: return .invalidSettings
        case 401: return .authentication
        case 403: return .permissionDenied
        case 404: return .notFound
        case 405, 413, 501: return .unsupported
        case 408, 504: return .timeout
        case 429: return .busy
        case 500...599: return .network
        default: return .invalidResponse
        }
    }
}
