import CryptoKit
import Foundation
import NSpaceContracts

/// 流式文件校验和计算：单遍 I/O 同步累加 MD5 与 SHA-256，支持协作取消
public enum FileHasher: FileHashService {
    public static func computeDigests(for url: URL, chunkSize: Int = 1_048_576) async throws -> FileDigestResult {
        try await computeDigests(for: url, chunkSize: chunkSize, progress: nil)
    }

    static func computeDigests(for url: URL, chunkSize: Int,
                               progress: (@Sendable (Int64) -> Void)?) async throws -> FileDigestResult {
        try Task.checkCancellation()
        let resolvedChunk = max(4096, chunkSize)
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            guard url.isFileURL, !url.path.utf8.contains(0) else {
                throw FileHashError(.logic, "请选择本地文件", path: url.path)
            }
            let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                throw FileHashError(.external, "读取失败: \(String(cString: strerror(errno)))", path: url.path)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
                throw FileHashError(.logic, "只能对普通文件计算校验和", path: url.path)
            }

            var md5 = Insecure.MD5()
            var sha256 = SHA256()
            var totalBytes: Int64 = 0

            while true {
                try Task.checkCancellation()
                let chunk: Data?
                do {
                    chunk = try handle.read(upToCount: resolvedChunk)
                } catch {
                    throw FileHashError(.external, "读取中断: \(error.localizedDescription)", path: url.path)
                }
                guard let chunk, !chunk.isEmpty else { break }
                try Task.checkCancellation()
                totalBytes += Int64(chunk.count)
                md5.update(data: chunk)
                sha256.update(data: chunk)
                progress?(totalBytes)
            }

            try Task.checkCancellation()
            let md5Hex = md5.finalize().map { String(format: "%02x", $0) }.joined()
            let shaHex = sha256.finalize().map { String(format: "%02x", $0) }.joined()
            return FileDigestResult(md5: md5Hex, sha256: shaHex, byteCount: totalBytes)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
