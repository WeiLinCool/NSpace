import Foundation
import NSpaceContracts

// FTPProvider(), SFTPProvider(), S3Provider(), WebDAVProvider(), CloudDriveProvider().
// One instance per session.
// Paths are decoded, relative to endpoint's base directory (S3: inside bucket).
// Use Task.checkCancellation() during I/O. Never log credentials, URLs or raw errors.
// Transfers are single regular files, create-only. Fail closed on conflicts (including
// empty files, directories and links). No implicit replacement, recursive operations
// or retries. Release resources on disconnect, including after a failed connect.
public protocol RemoteProvider: Sendable {
    func connect(_ settings: RemoteSettings) async throws
    func disconnect() async
    func list(_ directory: RemotePath) async throws -> [RemoteEntry]
    /// directory is a user-selected local folder. Return the newly created file URL.
    func download(_ path: RemotePath, to directory: URL) async throws -> URL
    /// destination is the FULL remote path, including the file name.
    func upload(_ file: URL, to destination: RemotePath) async throws
}

// Shared internal utilities in RemoteLocalFiles.swift:
// try RemoteLocalFiles.validateUpload(file) -> Void
// try await RemoteLocalFiles.download(path, to: directory) { temporaryURL in
//     ... write only to this private, initially absent file, then close it ...
// } -> URL (exclusive commit; cleanup on error/cancellation)

public enum RemoteKind: String, CaseIterable, Sendable {
    case ftp, sftp, s3, webDAV, cloudDrive
}

/// In memory only. For S3 username = access key, password = secret, token = optional
/// session token. For bearer auth use token. For SFTP identityFile is optional.
/// Cloud Drive uses a user-selected local sync directory as the endpoint.
public struct RemoteSettings: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let kind: RemoteKind
    public let endpoint: URL
    public let username: String
    public let password: String
    public let token: String
    public let bucket: String
    public let region: String
    public let identityFile: URL?

    public init(kind: RemoteKind, endpoint: URL, username: String = "", password: String = "",
                token: String = "", bucket: String = "", region: String = "us-east-1",
                identityFile: URL? = nil) throws {
        try Self.validateEndpoint(endpoint, for: kind)
        if kind == .cloudDrive, endpoint.isFileURL,
           !username.isEmpty || !password.isEmpty || !token.isEmpty || identityFile != nil {
            throw RemoteError.invalidSettings
        }
        guard [username, password, token, bucket, region].allSatisfy({
            $0.rangeOfCharacter(from: .controlCharacters) == nil
        }) else { throw RemoteError.invalidSettings }
        self.kind = kind
        self.endpoint = endpoint
        self.username = username
        self.password = password
        self.token = token
        self.bucket = bucket
        self.region = region
        self.identityFile = identityFile
    }

    public var description: String { "RemoteSettings(\(kind.rawValue))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["kind": kind]) }
}

public struct RemotePath: Hashable, Sendable {
    public let components: [String]
    public static let root = RemotePath(validated: [])
    public var isRoot: Bool { components.isEmpty }
    public var name: String { components.last ?? "" }
    public var path: String { "/" + components.joined(separator: "/") }
    public var parent: RemotePath { RemotePath(validated: Array(components.dropLast())) }

    private init(validated: [String]) { components = validated }

    // A server may distinguish canonically equivalent Unicode spellings.
    public static func == (lhs: RemotePath, rhs: RemotePath) -> Bool {
        lhs.components.count == rhs.components.count &&
            zip(lhs.components, rhs.components).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    public func hash(into hasher: inout Hasher) {
        for component in components { hasher.combine(component) }
    }

    public init(_ path: String) throws {
        if path == "/" || path.isEmpty { self = .root; return }
        // A leading combining mark can form a single Character with the
        // preceding slash. Split UTF-8, preserving empty components for rejection.
        let relative = path.utf8.dropFirst(path.utf8.first == 47 ? 1 : 0)
        let parts = relative.split(separator: 47, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        for part in parts { try Self.validateComponent(part) }
        self.init(validated: parts)
    }

    public func appending(_ name: String) throws -> RemotePath {
        try Self.validateComponent(name)
        return RemotePath(validated: components + [name])
    }

    public static func validateComponent(_ name: String) throws {
        // Check scalar separators too: a combining mark can hide a slash from Character equality.
        var candidate = name
        for _ in 0..<4 {
            guard !candidate.isEmpty, candidate != ".", candidate != "..",
                  !candidate.utf8.contains(47), !candidate.utf8.contains(92),
                  candidate.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw RemoteError.invalidPath
            }
            guard candidate.utf8.contains(37), let decoded = candidate.removingPercentEncoding else { return }
            candidate = decoded
        }
        throw RemoteError.invalidPath
    }
}

public struct RemoteEntry: Sendable, Hashable {
    public let path: RemotePath
    public let isDirectory: Bool
    public let size: Int64?
    public let modified: Date?
    public var name: String { path.name }
    // Only local file providers can bind an entry to a filesystem identity.
    // A refreshed row with a different identity invalidates the old selection.
    var localID: RemoteFileID?

    public init(path: RemotePath, isDirectory: Bool, size: Int64? = nil, modified: Date? = nil) {
        self.path = path
        self.isDirectory = isDirectory
        self.size = isDirectory ? nil : size
        self.modified = modified
    }
}

/// Stable, non-sensitive codes only. UI localizes these, never underlying errors.
public enum RemoteError: String, ClassifiedError, CaseIterable {
    case invalidSettings, invalidPath, notConnected, authentication, permissionDenied
    case notFound, conflict, unsupported, invalidResponse, network, timeout, cancelled
    case localIO, hostKey, busy
    /// The peer may already have committed. Reconcile before any retry.
    case outcomeUnknown

    public var errorClass: ErrorClass {
        switch self {
        case .network, .timeout, .busy: .transient
        case .invalidResponse: .logic
        default: .external
        }
    }

    public var localizedDescription: String { "remote.error." + rawValue }
}

extension RemoteSettings {
    private static func validateEndpoint(_ url: URL, for kind: RemoteKind) throws {
        guard url.baseURL == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { throw RemoteError.invalidSettings }
        if kind == .cloudDrive, url.isFileURL {
            guard (parts.host ?? "").isEmpty, parts.port == nil, url.path.hasPrefix("/"),
                  url.path.rangeOfCharacter(from: .controlCharacters) == nil,
                  !url.pathComponents.contains(".."), !url.pathComponents.contains(".") else {
                throw RemoteError.invalidPath
            }
            return
        }
        guard let host = parts.host, !host.isEmpty, !host.hasPrefix("-"),
              parts.encodedHost?.contains("%") == false,
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let scheme = parts.scheme?.lowercased(),
              (1...65535).contains(parts.port ?? 1) else { throw RemoteError.invalidSettings }
        switch kind {
        case .ftp: guard scheme == "ftp" else { throw RemoteError.invalidSettings }
        case .sftp: guard scheme == "sftp" else { throw RemoteError.invalidSettings }
        case .cloudDrive: throw RemoteError.invalidSettings
        case .s3, .webDAV:
            let loopback = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())
            guard scheme == "https" || (scheme == "http" && loopback) else {
                throw RemoteError.invalidSettings
            }
        }
        let encoded = parts.percentEncodedPath
        let segments = encoded.split(separator: "/", omittingEmptySubsequences: false)
        for component in segments.dropFirst().dropLast(encoded.hasSuffix("/") ? 1 : 0) {
            guard let decoded = component.removingPercentEncoding else { throw RemoteError.invalidPath }
            try RemotePath.validateComponent(decoded)
        }
    }
}

/// A new session for each connection. Directory state is published only after a
/// complete, validated list. Cancelling the calling Task cancels the provider operation.
public actor RemoteSession {
    let provider: any RemoteProvider
    var current: RemoteDirectory?
    var active: (@Sendable () async -> Void)?
    var closed = false

    public init(kind: RemoteKind) {
        provider = RemoteProviderFactory.make(kind)
    }

    init(provider: any RemoteProvider) { self.provider = provider }

    public func connect(_ settings: RemoteSettings) async throws -> RemoteDirectory {
        guard current == nil else { throw RemoteError.busy }
        return try await read(.root, connecting: settings)
    }

    public func navigate(to directory: RemotePath) async throws -> RemoteDirectory {
        guard current != nil else { throw RemoteError.notConnected }
        return try await read(directory, connecting: nil)
    }

    public func disconnect() async {
        closed = true
        current = nil
        await active?()
        await provider.disconnect()
    }
}

public struct RemoteDirectory: Sendable, Equatable {
    public let path: RemotePath
    public let entries: [RemoteEntry]
    /// Entries that could not safely be represented. A nonzero count means the
    /// visible rows are a subset, even when the visible list is empty.
    public internal(set) var omittedCount = 0
    var localID: RemoteFileID?
}

/// Register this node for .copy on a dedicated OperationKernel. Only the local
/// selection goes into the spec. No remote endpoint or credentials in Run history.
public struct RemoteTransferNode: OperationNode {
    public enum Transfer: Sendable {
        case download(RemoteEntry, to: URL)
        case upload(URL, to: RemotePath)
    }

    let session: RemoteSession
    let transfer: Transfer
    /// Per-operation acknowledgement, kept out of the kernel's local URL history.
    public var onUpload: (@Sendable (RemotePath) -> Void)?
    private let waitForTotals: (@Sendable (UUID, Int64) async -> Void)?

    public init(session: RemoteSession, transfer: Transfer) {
        self.session = session
        self.transfer = transfer
        waitForTotals = nil
    }

    /// An asynchronous event sink can acknowledge each totals update before
    /// progress and the terminal receipt are delivered. Direct sinks need no hook.
    public init(session: RemoteSession, transfer: Transfer,
                waitForTotals: @escaping @Sendable (UUID, Int64) async -> Void) {
        self.session = session
        self.transfer = transfer
        self.waitForTotals = waitForTotals
    }

    public var spec: OperationSpec {
        switch transfer {
        case let .download(_, directory): OperationSpec(kind: .copy, sources: [], destination: directory)
        case let .upload(file, _): OperationSpec(kind: .copy, sources: [file])
        }
    }

    public func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        guard spec.kind == .copy, spec.sources == self.spec.sources,
              spec.destination == self.spec.destination else { throw RemoteError.invalidSettings }
        return try await session.perform(transfer, context: context, waitForTotals: waitForTotals,
                                         onUpload: onUpload)
    }
}
