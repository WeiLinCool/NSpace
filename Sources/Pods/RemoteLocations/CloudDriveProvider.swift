import Darwin
import Foundation
import Synchronization

/// The user chooses a Finder folder, including iCloud Drive, a File Provider location
/// or a mounted/synced drive. No account enumeration, vendor APIs or persistent grants.
/// Success means the local file is committed; the provider owns subsequent cloud sync.
actor CloudDriveProvider: RemoteProvider {
    private var root: CloudDriveRoot?
    // Direct provider clients have no RemoteSession to retain their selection.
    private var lastListing: RemoteDirectory?

    func connect(_ settings: RemoteSettings) throws {
        disconnect()
        try Task.checkCancellation()
        guard settings.kind == .cloudDrive, settings.endpoint.isFileURL,
              settings.username.isEmpty, settings.password.isEmpty, settings.token.isEmpty
        else { throw RemoteError.invalidSettings }
        root = try CloudDriveRoot(settings.endpoint)
    }

    func disconnect() {
        lastListing = nil
        root?.invalidate()
        root = nil
    }

    func list(_ directory: RemotePath) async throws -> [RemoteEntry] {
        let listing = try await snapshot(directory, from: lastListing)
        lastListing = listing
        return listing.entries
    }

    /// Session clients supply the last *published* directory. A rejected or
    /// cancelled navigation must never change the identities used for transfer.
    func snapshot(_ directory: RemotePath, from previous: RemoteDirectory?) async throws -> RemoteDirectory {
        guard let root else { throw RemoteError.notConnected }
        let folder = try root.directory(directory)
        defer { close(folder) }
        let id = try RemoteFileID.of(folder)
        if let selected = previous?.entries.first(where: { $0.isDirectory && $0.path == directory }),
           selected.localID != id { throw RemoteError.invalidPath }
        let listing = try await CloudDriveIO().reading(root.url(directory)) {
            try root.verify(id, at: directory)
            // fdopendir takes ownership. Use fstatat for metadata only, never resolve
            // shortcuts, open file contents or request all placeholders while browsing.
            let fd = dup(folder)
            guard fd >= 0 else { throw CloudDriveIO.error() }
            guard let stream = fdopendir(fd) else { close(fd); throw RemoteError.localIO }
            defer { closedir(stream) }
            var entries = [RemoteEntry]()
            var omitted = 0
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let item = readdir(stream) else {
                    guard errno == 0 else { throw CloudDriveIO.error() }
                    try root.verify(id, at: directory)
                    return RemoteDirectory(path: directory, entries: entries, omittedCount: omitted, localID: id)
                }
                let length = Int(item.pointee.d_namlen)
                let name = withUnsafeBytes(of: &item.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                if name == "." || name == ".." { continue }
                guard let name, let path = try? directory.appending(name) else { omitted += 1; continue }
                var info = stat()
                guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue } // concurrent removal
                    throw CloudDriveIO.error()
                }
                let type = info.st_mode & S_IFMT
                guard type == S_IFDIR || type == S_IFREG else { omitted += 1; continue }
                let time = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
                var entry = RemoteEntry(path: path, isDirectory: type == S_IFDIR, size: info.st_size,
                                        modified: Date(timeIntervalSince1970: time))
                entry.localID = RemoteFileID(info)
                entries.append(entry)
            }
        }
        try Task.checkCancellation()
        guard self.root === root else { throw CancellationError() }
        return listing
    }

    func download(_ path: RemotePath, to directory: URL) async throws -> URL {
        try await download(path, to: directory, from: lastListing)
    }

    func download(_ path: RemotePath, to directory: URL, from listing: RemoteDirectory?) async throws -> URL {
        guard let root else { throw RemoteError.notConnected }
        guard !path.isRoot else { throw RemoteError.invalidPath }
        let parent = try root.directory(path.parent)
        defer { close(parent) }
        let parentID = try RemoteFileID.of(parent)
        if listing?.path == path.parent, listing?.localID != parentID { throw RemoteError.invalidPath }
        var info = stat()
        guard fstatat(parent, path.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw CloudDriveIO.error() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw RemoteError.invalidPath }
        if let selected = listing?.entries.first(where: { $0.path == path }),
           selected.localID != RemoteFileID(info) { throw RemoteError.invalidPath }
        let source = info
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        return try await RemoteLocalFiles.download(path, to: directory) { temporary in
            try await CloudDriveIO().reading(root.url(path)) {
                try root.verify(parentID, at: path.parent)
                try CloudDriveIO.copy(path.name, at: parent, to: CloudDriveIO.output(temporary.path),
                                      expected: source)
                try root.verify(parentID, at: path.parent)
            }
        }
    }

    func upload(_ file: URL, to destination: RemotePath) async throws {
        _ = try await upload(file, to: destination, from: lastListing, expected: nil)
    }

    func upload(_ file: URL, to destination: RemotePath, from listing: RemoteDirectory?,
                expected: stat?) async throws -> Int64 {
        guard let root else { throw RemoteError.notConnected }
        guard !destination.isRoot else { throw RemoteError.invalidPath }
        try Task.checkCancellation()
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let source = try expected ?? RemoteLocalFiles.uploadInfo(file)
        let parent = try root.directory(destination.parent)
        defer { close(parent) }
        let parentID = try RemoteFileID.of(parent)
        if listing?.path == destination.parent, listing?.localID != parentID { throw RemoteError.invalidPath }
        var info = stat()
        if fstatat(parent, destination.name, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw RemoteError.conflict }
        guard errno == ENOENT else { throw CloudDriveIO.error() }

        return try await CloudDriveIO().reading(file, writing: root.url(destination)) {
            try root.verify(parentID, at: destination.parent)
            let staging = ".nspace-upload-\(UUID().uuidString)"
            let output = try CloudDriveIO.output(staging, at: parent)
            var staged = stat()
            guard fstat(output.fileDescriptor, &staged) == 0 else {
                unlinkat(parent, staging, 0)
                throw RemoteError.localIO
            }
            let stagedID = RemoteFileID(staged)
            do {
                try CloudDriveIO.copy(file.path, to: output, expected: source)
                var ready = stat()
                guard fstatat(parent, staging, &ready, AT_SYMLINK_NOFOLLOW) == 0,
                      stagedID == RemoteFileID(ready), ready.st_nlink == 1,
                      ready.st_size == source.st_size else { throw RemoteError.localIO }
                try root.verify(parentID, at: destination.parent)
                try Task.checkCancellation()
                // A sync client may have populated the destination during the copy.
                guard renameatx_np(parent, staging, parent, destination.name, UInt32(RENAME_EXCL)) == 0 else {
                    throw CloudDriveIO.error()
                }
                return ready.st_size
            } catch {
                if stagedID.matches(staging, at: parent) { unlinkat(parent, staging, 0) }
                throw error
            }
        }
    }
}

/// Pin the selected root for the session. All descendant access goes through
/// openat with O_NOFOLLOW_ANY, not through a path-prefix or a check-then-open.
private final class CloudDriveRoot: Sendable {
    private let endpoint: URL
    private let scoped: Bool
    private let fd: Int32
    private let valid = Mutex(true)

    init(_ endpoint: URL) throws {
        self.endpoint = endpoint
        scoped = endpoint.startAccessingSecurityScopedResource()
        fd = open(endpoint.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let failure = CloudDriveIO.error()
            if scoped { endpoint.stopAccessingSecurityScopedResource() }
            throw failure
        }
    }

    deinit {
        close(fd)
        if scoped { endpoint.stopAccessingSecurityScopedResource() }
    }

    // A coordinator may still hold this root across a direct provider reconnect.
    func invalidate() { valid.withLock { $0 = false } }

    func url(_ path: RemotePath) -> URL {
        path.components.reduce(endpoint) { $0.appendingPathComponent($1, isDirectory: false) }
    }

    func directory(_ path: RemotePath) throws -> Int32 {
        try Task.checkCancellation()
        guard valid.withLock({ $0 }) else { throw CancellationError() }
        guard try RemoteFileID.of(fd).matches(endpoint.path) else { throw RemoteError.invalidPath }
        let relative = path.isRoot ? "." : path.components.joined(separator: "/")
        let opened = openat(fd, relative, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard opened >= 0 else { throw CloudDriveIO.error() }
        return opened
    }

    func verify(_ id: RemoteFileID, at path: RemotePath) throws {
        let current = try directory(path)
        defer { close(current) }
        guard try RemoteFileID.of(current) == id else { throw RemoteError.invalidPath }
    }
}
