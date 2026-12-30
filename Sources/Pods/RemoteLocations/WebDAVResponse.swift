import Foundation

enum WebDAVResponse {
    static func error(_ status: Int) -> RemoteError {
        switch status {
        case 401, 407: .authentication
        case 403: .permissionDenied
        case 404, 410: .notFound
        case 405, 501: .unsupported
        case 408, 504: .timeout
        case 409, 412: .conflict
        case 423, 429: .busy
        case 500...599: .network
        default: .invalidResponse
        }
    }

    /// Servers may return a status page for a successful PUT. DAV:error and
    /// multistatus are never confirmation of a completed single-file PUT.
    static func validatePut(_ body: Data, mimeType: String?) throws {
        let type = mimeType?.lowercased() ?? ""
        let xml = type.hasSuffix("/xml") || type.hasSuffix("+xml")
        let prefix = body.drop(while: { [9, 10, 13, 32].contains($0) })
        guard xml || prefix.first == 60 || prefix.starts(with: [0xef, 0xbb, 0xbf]) else { return }
        if !xml {
            let start = String(decoding: prefix.prefix(16), as: UTF8.self).lowercased()
            if start.hasPrefix("<!doctype html") || start.hasPrefix("<html") { return }
        }

        let parser = try WebDAVListing.xmlParser(body)
        let document = PutDocument()
        parser.delegate = document
        guard parser.parse(), parser.parserError == nil, !document.failed else { throw RemoteError.invalidResponse }
    }

    private final class PutDocument: NSObject, XMLParserDelegate {
        var failed = false

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if ["error", "multistatus"].contains(element.lowercased()) {
                failed = true
                parser.abortParsing()
            }
        }
    }
}
