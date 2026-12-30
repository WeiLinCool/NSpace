import Foundation
import Testing
@testable import FileHash

struct FileHashCancellationTests {
    @Test func cancellingCallerStopsAtNextChunk() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent("nspace-uitest-hash-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("data")
        try Data(repeating: 42, count: 16 * 4096).write(to: url)
        let (stream, updates) = AsyncStream<Int64>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        let task = Task {
            defer { updates.finish() }
            return try await FileHasher.computeDigests(for: url, chunkSize: 4096) { bytes in
                updates.yield(bytes)
                if bytes == 4096 { _ = resume.wait(timeout: .now() + 5) }
            }
        }
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()
        task.cancel()
        resume.signal()
        #expect(first == 4096)
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let next = await iterator.next()
        #expect(next == nil)
        #expect(try await FileHasher.computeDigests(for: url).byteCount == 16 * 4096)
    }
}
