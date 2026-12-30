import CryptoKit
import Darwin
import Foundation

enum S3Transfer {
    /// Sign exactly what URLSession will send, even if the selected path is replaced
    /// during hashing. Never let a later file reopen follow a swapped-in symlink.
    static func withSnapshot(of source: URL, send: (URL, String) async throws -> Void) async throws {
        try Task.checkCancellation()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nspace-s3-\(UUID())")
        guard mkdir(folder.path, 0o700) == 0 else { throw RemoteError.localIO }
        defer { rmdir(folder.path) }
        let snapshot = folder.appendingPathComponent("upload")
        defer { unlink(snapshot.path) }
        var hash = SHA256()
        try copy(source, to: snapshot) { hash.update(data: $0) }
        try await send(snapshot, S3Signature.hex(hash.finalize()))
    }

    private static func copy(_ source: URL, to target: URL, consume: (Data) -> Void) throws {
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw RemoteError.localIO }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var start = stat()
        guard fstat(fd, &start) == 0, start.st_mode & S_IFMT == S_IFREG else { throw RemoteError.invalidPath }
        if start.st_size > 5 * 1024 * 1024 * 1024 { throw RemoteError.unsupported }

        let out = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw RemoteError.localIO }
        let output = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        var copied: Int64 = 0
        while true {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty else { break }
            copied += Int64(data.count)
            guard copied <= start.st_size else { throw RemoteError.localIO }
            consume(data)
            try output.write(contentsOf: data)
        }
        try output.close()
        var finish = stat()
        guard copied == start.st_size, fstat(fd, &finish) == 0,
              start.st_mtimespec.tv_sec == finish.st_mtimespec.tv_sec,
              start.st_mtimespec.tv_nsec == finish.st_mtimespec.tv_nsec else { throw RemoteError.localIO }
    }
}
