import Foundation

typealias FTPProvider = FTPTransferSession<FTPWireClient>

extension FTPTransferSession where Wire == FTPWireClient {
    /// Callers displaying the returned path may accept a server-selected name.
    /// The Void-returning RemoteProvider method remains exact-name only.
    func uploadNamed(_ file: URL, to destination: RemotePath) async throws -> RemotePath {
        try await upload(file, to: destination) { wire, input, job in
            try wire.putUnique(input, at: destination, allowAlternate: true, job)
        }
    }
}

struct FTPWireClient: FTPWire {
    private let base: RemotePath
    var store: FTPUniqueStore
    var send: @Sendable (FTPRequest, FTPJob) throws -> Data

    init(_ settings: RemoteSettings) throws {
        let curl = try FTPCurl(settings: settings)
        base = curl.base
        send = curl.execute
        store = try FTPUniqueStore(settings)
    }

    private func absolute(_ path: RemotePath) throws -> RemotePath {
        try path.components.reduce(base) { try $0.appending($1) }
    }

    private func listing(_ path: RemotePath, _ job: FTPJob) throws -> FTPListing {
        try FTPListing(send(.list(path), job), job: job)
    }

    // MLSD, not a best-effort parse of human "LIST" output. Unknown objects
    // (including links) occupy their names but cannot be navigated or read.
    private func inspect(_ path: RemotePath, _ job: FTPJob) throws -> FTPListing {
        var directory = base
        var contents = try listing(directory, job)
        for component in path.components {
            guard let item = contents[component] else { throw RemoteError.notFound }
            guard item.type == "dir" else { throw RemoteError.invalidPath }
            directory = try directory.appending(component)
            contents = try listing(directory, job)
        }
        return contents
    }

    func list(_ path: RemotePath, _ job: FTPJob) throws -> [RemoteEntry] {
        let contents = try inspect(path, job)
        return try contents.items.values.compactMap { item in
            try job.check()
            guard item.type == "dir" || item.type == "file" else { return nil }
            return RemoteEntry(path: try path.appending(item.name), isDirectory: item.type == "dir",
                               size: item.size, modified: item.modified)
        }
    }

    func get(_ path: RemotePath, to output: FileHandle, _ job: FTPJob) throws {
        let contents = try inspect(path.parent, job)
        guard let item = contents[path.name] else { throw RemoteError.notFound }
        guard item.type == "file" else { throw RemoteError.invalidPath }
        _ = try send(.download(absolute(path), output), job)
        if let size = item.size, try output.offset() != size { throw RemoteError.invalidResponse }
    }

    func put(_ input: FileHandle, at path: RemotePath, _ job: FTPJob) throws {
        _ = try putUnique(input, at: path, allowAlternate: false, job)
    }

    func putUnique(_ input: FileHandle, at path: RemotePath, allowAlternate: Bool,
                   _ job: FTPJob) throws -> RemotePath {
        let current = try inspect(path.parent, job)
        guard current[path.name] == nil else { throw RemoteError.conflict }
        // This snapshot is a conflict hint only. STOU provides exclusive creation.
        let destination = try absolute(path)
        let actual = try store.upload(input, destination: destination, job: job) { name in
            current[name] == nil && (allowAlternate || name.utf8.elementsEqual(path.name.utf8))
        }
        return try path.parent.appending(actual)
    }
}

struct FTPListing {
    struct Item {
        let name: String
        let type: String
        let size: Int64?
        let modified: Date?
    }
    private(set) var items = [Data: Item]()
    subscript(_ name: String) -> Item? { items[Data(name.utf8)] }

    init(_ data: Data, job: FTPJob? = nil) throws {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "yyyyMMddHHmmss"
        // MLSD framing uses bytes. Swift Character equality merges the delimiter
        // with a leading combining mark, and String keys merge NFC/NFD names.
        for raw in data.split(separator: UInt8(10)) {
            try job?.check()
            let line = raw.last == 13 ? raw.dropLast() : raw
            guard let space = line.firstIndex(of: 32), line[..<space].last == 59,
                  let header = String(data: line[..<space], encoding: .utf8),
                  let name = String(data: line[line.index(after: space)...], encoding: .utf8),
                  items.count < 100_000 else { throw RemoteError.invalidResponse }
            var facts = [String: String]()
            for field in header.split(separator: ";") {
                guard let separator = field.firstIndex(of: "=") else { throw RemoteError.invalidResponse }
                let key = field[..<separator].lowercased()
                guard !key.isEmpty, facts[key] == nil else { throw RemoteError.invalidResponse }
                facts[key] = String(field[field.index(after: separator)...])
            }
            guard let type = facts["type"]?.lowercased() else { throw RemoteError.invalidResponse }
            if type == "cdir" || type == "pdir" { continue }
            try RemotePath.validateComponent(name)
            guard self[name] == nil else { throw RemoteError.invalidResponse }
            let size = facts["size"].flatMap(Int64.init)
            if facts["size"] != nil, (size ?? -1) < 0 { throw RemoteError.invalidResponse }
            let modified = facts["modify"].flatMap { date.date(from: String($0.prefix(14))) }
            items[Data(name.utf8)] = Item(name: name, type: type, size: size, modified: modified)
        }
    }
}
