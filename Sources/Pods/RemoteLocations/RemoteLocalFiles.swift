import Darwin
import Foundation
import Synchronization

struct RemoteFileID: Hashable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let birthSeconds: Int
    private let birthNanos: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanos = info.st_birthtimespec.tv_nsec
    }

    static func of(_ fd: Int32) throws -> Self {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RemoteError.localIO }
        return Self(info)
    }

    func matches(_ name: String, at parent: Int32 = AT_FDCWD) -> Bool {
        var info = stat()
        return fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && Self(info) == self
    }
}

/// A name may be reused while the provider is still unwinding. Keep the file
/// open through receipt construction and use the size observed at publication.
private final class PublishedDownload: Sendable {
    private let file: FileHandle
    private let id: RemoteFileID
    private let requested: URL
    let bytes: Int64

    init(parent: Int32, name: String, requested: URL) throws {
        let fd = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RemoteError.localIO }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw RemoteError.localIO
        }
        id = RemoteFileID(info)
        bytes = info.st_size
        self.requested = requested
    }

    func isStaged(in stage: Int32) -> Bool {
        var info = stat()
        return fstatat(stage, "payload", &info, AT_SYMLINK_NOFOLLOW) == 0 &&
            RemoteFileID(info) == id && info.st_nlink == 1 && info.st_size == bytes
    }

    func location() throws -> URL {
        if id.matches(requested.path) { return requested }
        // The directory moved immediately after the exclusive rename.
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let path: String? = buffer.withUnsafeMutableBufferPointer { bytes in
            guard let start = bytes.baseAddress, fcntl(file.fileDescriptor, F_GETPATH, start) == 0 else { return nil }
            return String(validatingCString: start)
        }
        guard let path, id.matches(path) else { throw RemoteError.localIO }
        return URL(fileURLWithPath: path, isDirectory: false)
    }
}

/// Keep all writes in this Pod. Stage on the selected volume and publish once.
enum RemoteLocalFiles {
    // Child tasks in the provider inherit only this transfer's slot. No change
    // to the URL-returning RemoteProvider API or per-provider global state.
    private final class DownloadSlot: Sendable {
        let path: RemotePath
        let directory: RemoteFileID
        let value = Mutex<PublishedDownload?>(nil)

        init(_ path: RemotePath, directory: URL) throws {
            self.path = path
            let folder = try localPath(directory)
            var info = stat()
            guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw RemoteError.localIO }
            self.directory = RemoteFileID(info)
        }
    }
    @TaskLocal private static var publication: DownloadSlot?

    private static func localPath(_ url: URL) throws -> String {
        let path = url.path
        guard url.isFileURL, url.baseURL == nil, (url.host ?? "").isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              path.hasPrefix("/"), !path.utf8.contains(0) else { throw RemoteError.invalidPath }
        return path
    }

    static func validateUpload(_ file: URL) throws {
        _ = try uploadInfo(file)
    }

    static func uploadInfo(_ file: URL) throws -> stat {
        let path = try localPath(file)
        try RemotePath.validateComponent(file.lastPathComponent)
        var info = stat()
        guard lstat(path, &info) == 0 else { throw RemoteError.localIO }
        guard info.st_mode & S_IFMT == S_IFREG else { throw RemoteError.invalidPath }
        guard access(path, R_OK) == 0 else { throw RemoteError.permissionDenied }
        return info
    }

    /// Providers taking a URL may reopen it after network preflight. Freeze the
    /// input once, preserving the basename. APFS clones share unchanged blocks.
    static func uploadSnapshot(_ file: URL, expected: stat,
                               send: (URL) async throws -> Void) async throws -> Int64 {
        try Task.checkCancellation()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-upload-\(UUID())", isDirectory: true)
        guard mkdir(dir.path, 0o700) == 0 else { throw RemoteError.localIO }
        defer { rmdir(dir.path) }
        let snapshot = dir.appendingPathComponent(file.lastPathComponent, isDirectory: false)
        defer { unlink(snapshot.path) }
        if try !CloudDriveIO.clone(file.path, to: snapshot.path, expected: expected) {
            try CloudDriveIO.copy(file.path, to: CloudDriveIO.output(snapshot.path), expected: expected)
        }
        let actual = try uploadInfo(snapshot)
        guard actual.st_size == expected.st_size else { throw RemoteError.localIO }
        try Task.checkCancellation()
        try await send(snapshot)
        return actual.st_size
    }

    static func receiving(_ path: RemotePath, to directory: URL,
                          perform: () async throws -> URL) async throws -> (url: URL, bytes: Int64) {
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        let slot = try DownloadSlot(path, directory: directory)
        let result: URL
        do {
            result = try await $publication.withValue(slot) { try await perform() }
        } catch {
            guard error is CancellationError || error as? RemoteError == .cancelled ||
                    (error as? URLError)?.code == .cancelled,
                  let committed = slot.value.withLock({ $0 }) else { throw error }
            return (try committed.location(), committed.bytes)
        }
        if let committed = slot.value.withLock({ $0 }) {
            return (try committed.location(), committed.bytes)
        }
        // Compatibility with custom providers that implement their own publication.
        let expected = directory.appendingPathComponent(path.name, isDirectory: false)
        guard slot.directory.matches(directory.path),
              result.path.utf8.elementsEqual(expected.path.utf8) else { throw RemoteError.invalidResponse }
        return (result, try uploadInfo(result).st_size)
    }

    static func download(_ path: RemotePath, to directory: URL,
                         write: @Sendable (URL) async throws -> Void) async throws -> URL {
        try Task.checkCancellation()
        try RemotePath.validateComponent(path.name)
        let folder = try localPath(directory)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(folder, flags)
        guard parent >= 0 else { throw RemoteError.localIO }
        defer { close(parent) }
        let parentID = try RemoteFileID.of(parent)
        if let publication, publication.path != path || publication.directory != parentID {
            throw RemoteError.invalidPath
        }

        // lstat semantics also catch dangling symlinks. Only ENOENT permits staging.
        var info = stat()
        if fstatat(parent, path.name, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw RemoteError.conflict }
        guard errno == ENOENT else { throw RemoteError.localIO }

        let staging = ".nspace-download-" + UUID().uuidString
        guard mkdirat(parent, staging, 0o700) == 0 else { throw RemoteError.localIO }
        let stage = openat(parent, staging, flags)
        guard stage >= 0 else {
            unlinkat(parent, staging, AT_REMOVEDIR)
            throw RemoteError.localIO
        }
        defer { close(stage) }
        let stageID = try RemoteFileID.of(stage)
        var published = false
        defer {
            if !published { unlinkat(stage, "payload", 0) }
            if stageID.matches(staging, at: parent) { unlinkat(parent, staging, AT_REMOVEDIR) }
        }
        let temporary = directory.appendingPathComponent(staging, isDirectory: true)
            .appendingPathComponent("payload", isDirectory: false)
        guard stageID.matches(temporary.deletingLastPathComponent().path) else { throw RemoteError.invalidPath }
        try await write(temporary)
        try Task.checkCancellation()
        let requested = directory.appendingPathComponent(path.name, isDirectory: false)
        let file = try PublishedDownload(parent: stage, name: "payload", requested: requested)
        guard parentID.matches(folder), stageID.matches(staging, at: parent) else { throw RemoteError.invalidPath }
        guard file.isStaged(in: stage) else { throw RemoteError.localIO }
        // No exists-then-overwrite fallback, even on filesystems lacking RENAME_EXCL.
        try Task.checkCancellation()
        guard renameatx_np(stage, "payload", parent, path.name, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? RemoteError.conflict : RemoteError.localIO
        }
        published = true
        publication?.value.withLock { $0 = file }
        return try file.location()
    }
}
