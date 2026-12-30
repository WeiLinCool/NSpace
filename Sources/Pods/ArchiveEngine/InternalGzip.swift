import Darwin
import Foundation
import zlib

/// 系统 libarchive 在 tar 结束块处就能返回 EOF，也不保证校验 gzip 尾部。
/// 用同一已打开的文件逐块校验所有成员的 CRC 和长度，不缓存解压内容。
enum GzipIntegrity {
    static func verify(_ fd: Int32, limit: Int64 = .max, check: () throws -> Void) throws {
        let invalid = ArchiveError(.external, "gzip 内容损坏、截断或校验失败")
        var magic: UInt16 = 0
        guard pread(fd, &magic, 2, 0) == 2 else { throw invalid }
        if magic.littleEndian == 0x9d1f { return } // 传统 compress (.Z) 没有 gzip 校验尾
        guard magic.littleEndian == 0x8b1f, lseek(fd, 0, SEEK_SET) == 0 else { throw invalid }
        let copy = dup(fd)
        guard copy >= 0 else { throw invalid }
        guard let stream = gzdopen(copy, "rb") else {
            close(copy)
            throw invalid
        }
        defer { gzclose(stream) }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 65_536, alignment: 16)
        defer { buffer.deallocate() }
        var remaining = limit
        while true {
            try check()
            let n = gzread(stream, buffer, 65_536)
            guard n >= 0 else { throw invalid }
            if n == 0 {
                var code: Int32 = 0
                _ = gzerror(stream, &code)
                guard code == Z_OK, gzeof(stream) != 0 else { throw invalid }
                return
            }
            remaining -= Int64(n)
            guard remaining >= 0 else { throw ArchiveBrowser.tooLarge }
        }
    }
}
