import Foundation

/// Only consume properties in a successful DAV:propstat, regardless of XML prefixes
/// and whether the status comes before or after the properties. Ignore extensions.
final class WebDAVListing: NSObject, XMLParserDelegate {
    static let byteLimit = 16 * 1024 * 1024

    private struct Properties {
        var status: Int?
        var isDirectory: Bool?
        var size: Int64?
        var modified: Date?
    }

    private let location: WebDAVPath
    private let directory: RemotePath
    private let dates = DateFormatter()
    private var stack = [String]()
    private var text = ""
    private var href: String?
    private var response = Properties()
    private var group = Properties()
    private var seen = Set<RemotePath>()
    private var entries = [RemoteEntry]()
    private var failure: RemoteError?

    init(_ location: WebDAVPath, directory: RemotePath) {
        self.location = location
        self.directory = directory
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.timeZone = TimeZone(secondsFromGMT: 0)
        dates.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
    }

    func parse(_ data: Data) throws -> [RemoteEntry] {
        try Task.checkCancellation()
        let parser = try Self.xmlParser(data)
        parser.delegate = self
        let success = parser.parse()
        try Task.checkCancellation()
        if let failure { throw failure }
        guard success, parser.parserError == nil, seen.contains(directory) else { throw RemoteError.invalidResponse }
        return entries
    }

    static func xmlParser(_ data: Data) throws -> XMLParser {
        // Only accept UTF-8, with no DTD (including internal entity expansion).
        guard data.count <= Self.byteLimit, !data.contains(0),
              let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw RemoteError.invalidResponse }
        // Prevent an encoding declaration from making the parser reinterpret the
        // bytes differently from the UTF-8 safety checks above.
        let document = xml.drop(while: { $0 == "\u{feff}" })
        if document.hasPrefix("<?xml") {
            guard let end = document.prefix(1024).range(of: "?>") else { throw RemoteError.invalidResponse }
            let declaration = document[..<end.lowerBound]
            if declaration.contains("encoding"),
               declaration.range(of: #"encoding\s*=\s*["']utf-8["']"#,
                                 options: [.regularExpression, .caseInsensitive]) == nil {
                throw RemoteError.invalidResponse
            }
        }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        return parser
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI ns: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard !Task.isCancelled, stack.count < 32, stack != ["multistatus", "response", "href"]
        else { parser.abortParsing(); return }
        stack.append(ns == "DAV:" ? element : "")
        text = ""
        if stack.count == 1 && stack[0] != "multistatus" { parser.abortParsing(); return }
        switch stack {
        case ["multistatus", "response"]:
            href = nil
            response = Properties()
        case ["multistatus", "response", "propstat"]:
            group = Properties()
        case ["multistatus", "response", "propstat", "prop", "resourcetype"]:
            group.isDirectory = false
        case ["multistatus", "response", "propstat", "prop", "resourcetype", "collection"]:
            group.isDirectory = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard text.utf8.count + string.utf8.count <= 32_768 else { parser.abortParsing(); return }
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let string = String(data: data, encoding: .utf8) else { parser.abortParsing(); return }
        self.parser(parser, foundCharacters: string)
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?,
                qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { stack.removeLast(); text = "" }
        do {
            switch stack {
            case ["multistatus", "response", "href"]:
                guard href == nil else { throw RemoteError.invalidResponse }
                href = value
            case ["multistatus", "response", "status"]:
                response.status = try status(value)
            case ["multistatus", "response", "propstat", "status"]:
                group.status = try status(value)
            case ["multistatus", "response", "propstat", "prop", "getcontentlength"]:
                if let size = Int64(value), size >= 0 { group.size = size }
            case ["multistatus", "response", "propstat", "prop", "getlastmodified"]:
                group.modified = dates.date(from: value)
            case ["multistatus", "response", "propstat"]:
                guard let status = group.status else { throw RemoteError.invalidResponse }
                if status == 200 {
                    response.isDirectory = group.isDirectory ?? response.isDirectory
                    response.size = group.size ?? response.size
                    response.modified = group.modified ?? response.modified
                } else if response.status == nil && group.isDirectory != nil {
                    response.status = status
                }
            case ["multistatus", "response"]:
                try finishResponse()
            default: break
            }
        } catch {
            failure = error as? RemoteError ?? .invalidResponse
            parser.abortParsing()
        }
    }

    private func status(_ value: String) throws -> Int {
        let fields = value.split(separator: " ")
        guard fields.count > 1, fields[0].hasPrefix("HTTP/"), fields[1].count == 3,
              let code = Int(fields[1]) else { throw RemoteError.invalidResponse }
        return code
    }

    private func finishResponse() throws {
        guard let href else { throw RemoteError.invalidResponse }
        let path = try location.member(href, in: directory)
        if let status = response.status, status != 200 {
            if path == directory { throw WebDAVResponse.error(status) }
            return
        }
        guard let collection = response.isDirectory, seen.insert(path).inserted else {
            throw RemoteError.invalidResponse
        }
        if path == directory {
            guard collection else { throw RemoteError.invalidPath }
        } else {
            entries.append(RemoteEntry(path: path, isDirectory: collection,
                                       size: response.size, modified: response.modified))
        }
    }
}
