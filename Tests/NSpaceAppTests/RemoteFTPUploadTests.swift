import Foundation
import NSpaceKernel
import Synchronization
import Testing
@testable import NSpaceApp
@testable import RemoteLocations

/// Only MLSD and the two transport streams are injected. Exercise FTPUniqueStore,
/// the real FTPProvider, RemoteSession and the runner's dedicated kernel together.
private final class UploadServer: Sendable {
    enum Mode { case alternate, cancelAfterAck, lostAck, wrongDirectory, refused }
    let mode: Mode
    let folder = "\u{301}folder"
    var actual: String { mode == .cancelAfterAck ? "\u{301}new.1" : "new.1" }
    let stored = Mutex<Data>(Data())
    let acknowledged = AsyncStream<Void>.makeStream()
    let sawCancellation = Mutex(false)
    init(_ mode: Mode) { self.mode = mode }

    func connect() async throws -> RemoteSession {
        let provider = FTPProvider { settings in
            var wire = try FTPWireClient(settings)
            wire.store.connect = { Stream(server: self, job: $0) }
            wire.send = { request, _ in
                guard case let .list(path) = request else { throw RemoteError.unsupported }
                if path.path == "/base" { return Data("type=dir; \(self.folder)\r\n".utf8) }
                guard path.path.utf8.elementsEqual("/base/\(self.folder)".utf8) else { throw RemoteError.invalidPath }
                let size = self.stored.withLock { $0.count }
                if size == 0 { return Data() }
                // A competing writer got the requested name while STOU was starting.
                return Data("type=file;size=1; new\r\ntype=file;size=\(size); \(self.actual)\r\n".utf8)
            }
            return wire
        }
        let session = RemoteSession(provider: provider)
        let endpoint = try #require(URL(string: "ftp://fixture.invalid/base/"))
        let root = try await session.connect(RemoteSettings(kind: .ftp, endpoint: endpoint))
        let child = try #require(root.entries.first)
        #expect(child.path == (try RemotePath("/" + folder)))
        _ = try await session.navigate(to: child.path)
        return session
    }

    private final class Stream: FTPProtectedStream {
        let server: UploadServer
        let job: FTPJob
        let control: Stream?
        var reply = ""
        var confirmed = false

        init(server: UploadServer, job: FTPJob, control: Stream? = nil) {
            self.server = server
            self.job = job
            self.control = control
        }

        func ready() {}
        func passive(port: UInt16) -> any FTPProtectedStream {
            Stream(server: server, job: job, control: self)
        }

        func send(_ bytes: Data) throws {
            if control != nil { server.stored.withLock { $0.append(bytes) }; return }
            switch String(decoding: bytes, as: UTF8.self) {
            case "USER anonymous\r\n": reply = "230 OK"
            case "PBSZ 0\r\n", "PROT P\r\n", "TYPE I\r\n": reply = "200 OK"
            case "CWD /base/\(server.folder)\r\n": reply = "250 OK"
            case "EPSV\r\n": reply = "229 (|||40123|)"
            case "STOU new\r\n":
                switch server.mode {
                case .wrongDirectory: reply = "150 FILE: /base/other/new.1"
                case .refused: reply = "550 denied"
                default: reply = "150 FILE: /base/\(server.folder)/\(server.actual)"
                }
            default: throw RemoteError.invalidResponse
            }
        }

        func receive() throws -> Data {
            guard !reply.isEmpty else { throw RemoteError.network }
            defer { reply = "" }
            confirmed = reply.hasPrefix("226")
            return Data((reply + "\r\n").utf8)
        }

        func finish() {
            if server.mode != .lostAck { control?.reply = "226 complete" }
        }

        func cancel() {
            // The transport is being released *after* the positive final reply.
            guard confirmed, server.mode == .cancelAfterAck else { return }
            server.acknowledged.continuation.yield()
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                do { try job.check() }
                catch { server.sawCancellation.withLock { $0 = true }; return }
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct RemoteFTPUploadTests {
    private func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-ftp-run-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    @Test(arguments: [false, true])
    func actualNameAndReceiptSurviveLateCancellation(cancel: Bool) async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("new")
        let bytes = Data((0..<70_009).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: source)
        let server = UploadServer(cancel ? .cancelAfterAck : .alternate)
        let session = try await server.connect()
        let folder = try RemotePath("/" + server.folder)
        let kernel = OperationKernel()
        let events = await kernel.projections()
        let task = Task {
            defer { server.acknowledged.continuation.finish() }
            return try await RemoteTransferRunner.runWithPath(.upload(source, to: folder), in: session, using: kernel)
        }
        if cancel {
            for await _ in server.acknowledged.stream { break }
            task.cancel()
        }
        let (outcome, actual) = try await task.value
        #expect(actual == (try folder.appending(server.actual)))
        #expect(server.stored.withLock { $0 } == bytes)
        if cancel {
            #expect(server.sawCancellation.withLock { $0 })
            guard case .uploaded(nil) = outcome else { Issue.record("expected refresh cancellation"); return }
        } else {
            guard case .uploaded(let listing?) = outcome else { Issue.record("expected refreshed rows"); return }
            #expect(listing.entries.first { $0.path == actual }?.size == 70_009)
            #expect(listing.entries.first { $0.name == "new" }?.size == 1)
        }
        var sawTotals = false
        for await p in events {
            if p.state == .running && p.bytesTotal == 70_009 { sawTotals = true }
            guard p.state.isTerminal else { continue }
            #expect(sawTotals && p.state == .completed)
            #expect(p.bytesDone == 70_009 && p.bytesTotal == 70_009)
            #expect(p.filesDone == 1 && p.filesTotal == 1)
            #expect(await kernel.receipt(p.id)?.bytesDone == 70_009)
            break
        }
        await session.disconnect()
    }

    @Test func missingOrInvalidAcknowledgementIsNotSuccess() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("new")
        try Data([1]).write(to: source)
        for mode in [UploadServer.Mode.lostAck, .wrongDirectory, .refused] {
            let server = UploadServer(mode)
            let session = try await server.connect()
            let expected: RemoteError = mode == .refused ? .unsupported : .outcomeUnknown
            let folder = try RemotePath(server.folder)
            await #expect(throws: expected) {
                try await RemoteTransferRunner.runWithPath(.upload(source, to: folder), in: session)
            }
            #expect(server.stored.withLock { $0.count } == (mode == .lostAck ? 1 : 0))
            await session.disconnect()
        }
    }

    @Test func missingProgressAcknowledgementTimesOut() async {
        let start = ContinuousClock.now
        await RemoteTransferRunner.waitForTotals(UUID(), bytes: 42, in: OperationKernel(), timeout: .milliseconds(25))
        #expect(start.duration(to: .now) < .seconds(2))
    }
}
