import Darwin
import Foundation

/// File Provider, iCloud Drive and mounted/synced folders are filesystem clients.
/// Coordinate actual reads (including materialization of online-only files) and writes.
/// This wrapper owns one coordinator per operation. Only cancel() is called concurrently.
final class CloudDriveIO: @unchecked Sendable {
    private let coordinator = NSFileCoordinator(filePresenter: nil)

    func reading<T: Sendable>(_ source: URL, writing destination: URL? = nil,
                              perform: @Sendable () throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            var result: Result<T, any Error>?
            var coordinationError: NSError?
            func access(_ read: URL, _ write: URL? = nil) {
                result = Result {
                    try Task.checkCancellation()
                    // Don't follow a presenter redirecting the access outside the selected location.
                    guard read.path == source.path, write?.path == destination?.path else {
                        throw RemoteError.invalidPath
                    }
                    return try perform()
                }
            }
            if let destination {
                coordinator.coordinate(readingItemAt: source, options: .withoutChanges,
                                       writingItemAt: destination, options: [], error: &coordinationError) {
                    access($0, $1)
                }
            } else {
                coordinator.coordinate(readingItemAt: source, options: .withoutChanges,
                                       error: &coordinationError) { access($0) }
            }
            guard let result else {
                try Task.checkCancellation()
                switch (coordinationError as? CocoaError)?.code {
                case .fileReadNoPermission, .fileWriteNoPermission, .fileWriteVolumeReadOnly:
                    throw RemoteError.permissionDenied
                case .fileReadNoSuchFile, .fileNoSuchFile: throw RemoteError.notFound
                case .fileWriteFileExists: throw RemoteError.conflict
                case .userCancelled: throw CancellationError()
                default: throw RemoteError.localIO
                }
            }
            return try result.get()
        } onCancel: {
            self.coordinator.cancel()
        }
    }

    static func error(_ code: Int32 = errno) -> RemoteError {
        switch code {
        case EEXIST, ENOTEMPTY: .conflict
        case EACCES, EPERM, EROFS: .permissionDenied
        case ENOENT: .notFound
        case ENOTDIR, ELOOP, EISDIR, ENAMETOOLONG: .invalidPath
        case EBUSY: .busy
        default: .localIO
        }
    }

    static func output(_ name: String, at parent: Int32 = AT_FDCWD) throws -> FileHandle {
        let fd = openat(parent, name, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw error() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func unchanged(_ info: stat, since expected: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && RemoteFileID(info) == RemoteFileID(expected) &&
            info.st_size == expected.st_size &&
            info.st_mtimespec.tv_sec == expected.st_mtimespec.tv_sec &&
            info.st_mtimespec.tv_nsec == expected.st_mtimespec.tv_nsec &&
            info.st_ctimespec.tv_sec == expected.st_ctimespec.tv_sec &&
            info.st_ctimespec.tv_nsec == expected.st_ctimespec.tv_nsec
    }

    static func checkSource(_ name: String, at parent: Int32 = AT_FDCWD, expected: stat) throws {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw error() }
        guard unchanged(info, since: expected) else { throw RemoteError.localIO }
    }

    /// Clone only an already-open, verified file. Cloning a pathname directly
    /// would also accept a directory substituted after preflight.
    static func clone(_ source: String, to snapshot: String, expected: stat) throws -> Bool {
        guard expected.st_flags == 0 else { return false }
        let fd = open(source, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw error() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, unchanged(info, since: expected) else { throw RemoteError.localIO }
        guard fclonefileat(fd, AT_FDCWD, snapshot, UInt32(CLONE_NOOWNERCOPY)) == 0 else { return false }
        try checkSource(source, expected: expected)
        return true
    }

    /// The source name is a single component under a pinned parent for cloud downloads,
    /// or the explicit path chosen in the local open panel for uploads.
    static func copy(_ source: String, at parent: Int32 = AT_FDCWD, to output: FileHandle,
                     expected: stat? = nil) throws {
        try Task.checkCancellation()
        let fd = openat(parent, source, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw error() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw RemoteError.invalidPath }
        if let expected, !unchanged(info, since: expected) { throw RemoteError.localIO }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var copied: Int64 = 0
        do {
            while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                guard chunk.count <= info.st_size - copied else { throw RemoteError.localIO }
                try output.write(contentsOf: chunk)
                copied += Int64(chunk.count)
            }
            var final = stat()
            guard copied == info.st_size, fstat(fd, &final) == 0, unchanged(final, since: info),
                  fstat(output.fileDescriptor, &final) == 0, final.st_size == copied,
                  final.st_nlink == 1 else { throw RemoteError.localIO }
            try output.close()
        } catch is CancellationError { throw CancellationError() }
        catch { throw RemoteError.localIO }
        try checkSource(source, at: parent, expected: info)
    }
}
