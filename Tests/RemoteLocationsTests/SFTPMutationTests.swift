import Foundation
import NSpaceContracts
import Testing
@testable import RemoteLocations

/// Relay real local OpenSSH v3 packets over anonymous pipes. Only the selected
/// acknowledgement is delayed or dropped. Never run ssh or open a socket.
@Suite struct SFTPMutationTests {
    enum Scenario: String, CaseIterable {
        case cancelOpen, cancelUnansweredOpen, lostOpen, cancelWrite, lostWrite, cleanupDenied, replaced
        case lateConflict, lostRename, cancelRename, cancelAfterCommit, abnormalExit, cancelRead
    }

    @Test(arguments: Scenario.allCases)
    func publicationAndCleanup(_ scenario: Scenario) async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory
            .appendingPathComponent("nspace-uitest-sftp-ack-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let actual = try #require(realpath(directory.path, nil))
        defer { free(actual) }
        let root = String(cString: actual)
        let remote = directory.appendingPathComponent("remote", isDirectory: true)
        let downloads = directory.appendingPathComponent("downloads", isDirectory: true)
        try fm.createDirectory(at: remote, withIntermediateDirectories: false)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        let data = Data((0..<98_321).map { UInt8(truncatingIfNeeded: $0 * 13) })
        let input = directory.appendingPathComponent("item")
        let target = remote.appendingPathComponent("item")
        try data.write(to: scenario == .cancelRead ? target : input)
        var parts = URLComponents()
        parts.scheme = "sftp"
        parts.host = "fixture.invalid"
        parts.path = root + "/remote"
        let settings = try RemoteSettings(kind: .sftp, endpoint: #require(parts.url))
        let provider = SFTPProvider { settings in
            var wire = try SFTPWire(settings)
            wire.subsystem = {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                process.arguments = ["-I", "-S", "-B", "-c", Self.relay, root, scenario.rawValue]
                process.currentDirectoryURL = directory
                process.environment = ["LC_ALL": "C", "HOME": root, "TMPDIR": root, "PATH": "/usr/bin:/bin"]
                return process
            }
            return wire
        }
        let session = RemoteSession(provider: provider)
        let listing = try await session.connect(settings)
        let transfer: RemoteTransferNode.Transfer
        if scenario == .cancelRead {
            transfer = .download(try #require(listing.entries.first), to: downloads)
        } else {
            transfer = .upload(input, to: .root)
        }
        let node = RemoteTransferNode(session: session, transfer: transfer)
        let context = NodeContext(operationID: UUID(), report: { _ in }, resolveConflicts: { _ in nil })
        let task = Task { try await node.execute(node.spec, context: context) }
        if [.cancelOpen, .cancelUnansweredOpen, .cancelWrite, .cancelRename,
            .cancelAfterCommit, .cancelRead].contains(scenario) {
            let marker = directory.appendingPathComponent("signal")
            for _ in 0..<400 {
                if fm.fileExists(atPath: marker.path) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(fm.fileExists(atPath: marker.path))
            if scenario == .cancelRead { await session.disconnect() }
            else { task.cancel() }
        }
        switch scenario {
        case .abnormalExit, .cancelAfterCommit, .cancelRename:
            let receipt = try await task.value
            #expect(receipt.bytesDone == data.count && receipt.filesDone == 1)
        case .cancelRead, .cancelWrite, .cancelOpen:
            await #expect(throws: CancellationError.self) { try await task.value }
        case .cleanupDenied, .lostOpen, .cancelUnansweredOpen, .lostRename, .replaced:
            await #expect(throws: RemoteError.outcomeUnknown) { try await task.value }
        case .lostWrite:
            await #expect(throws: RemoteError.network) { try await task.value }
        case .lateConflict:
            await #expect(throws: RemoteError.conflict) { try await task.value }
        }

        let files = try fm.contentsOfDirectory(atPath: remote.path)
        let temporary = files.filter { $0.hasPrefix(".nspace-") }
        switch scenario {
        case .lostOpen, .cancelUnansweredOpen, .cleanupDenied, .lostRename, .replaced:
            #expect(temporary.count == 1)
            let residual = try Data(contentsOf: remote.appendingPathComponent(#require(temporary.first)))
            if scenario == .lostOpen || scenario == .cancelUnansweredOpen { #expect(residual.isEmpty) }
            else if scenario == .cleanupDenied { #expect(residual == data.prefix(32_768)) }
            else if scenario == .replaced { #expect(residual == Data(repeating: 7, count: 32_768)) }
            else { #expect(residual == Data("unrelated".utf8)) }
        default: #expect(temporary.isEmpty)
        }
        if [.cancelRead, .abnormalExit, .cancelAfterCommit, .cancelRename, .lostRename].contains(scenario) {
            #expect(try Data(contentsOf: target) == data)
        } else if scenario == .lateConflict {
            #expect(try Data(contentsOf: target) == Data("preserve".utf8))
        } else {
            #expect(!files.contains("item"))
        }
        #expect(try fm.contentsOfDirectory(atPath: downloads.path).isEmpty)
        await session.disconnect()
        try await provider.connect(settings)
        #expect(try await provider.list(.root).count == files.count)
        await provider.disconnect()
    }

    private static let relay = #"""
    import os, subprocess, sys, time
    root, mode = sys.argv[1:]
    assert os.path.basename(root).startswith("nspace-uitest-sftp-ack-")
    assert os.path.samefile(root, os.getcwd())
    dest = root + "/remote/item"
    args = ["/usr/libexec/sftp-server", "-e", "-l", "ERROR", "-d", root]
    if mode == "cleanupDenied": args += ["-P", "remove"]
    proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL)
    def frame(src):
        header = src.read(4)
        if len(header) != 4: return None
        size = int.from_bytes(header, "big")
        assert 5 <= size <= 1048576
        return header + src.read(size)
    def send(reply):
        sys.stdout.buffer.write(reply)
        sys.stdout.buffer.flush()
    def signal():
        with open(root + "/signal", "xb") as f: f.write(b"1")
    rc = 0
    try:
        while True:
            req = frame(sys.stdin.buffer)
            if not req: break
            op = req[4]
            if op == 18 and mode == "lateConflict":
                with open(dest, "xb") as f: f.write(b"preserve")
            if op == 3:
                size = int.from_bytes(req[9:13], "big")
                temporary = os.fsdecode(req[13:13+size])
                flags = int.from_bytes(req[13+size:17+size], "big")
            proc.stdin.write(req)
            proc.stdin.flush()
            reply = frame(proc.stdout)
            if not reply: break
            if op == 3 and reply[4] == 102 and flags & 32:
                if mode == "lostOpen":
                    rc = 17
                    break
                if mode in ("cancelOpen", "cancelUnansweredOpen"):
                    signal()
                    time.sleep(0.35 if mode == "cancelOpen" else 6)
            if op == 6 and mode in ("lostWrite", "cleanupDenied", "replaced"):
                if mode == "replaced":
                    assert temporary.startswith(root + "/remote/.nspace-")
                    os.unlink(temporary)
                    with open(temporary, "xb") as f: f.write(bytes([7]) * 32768)
                rc = 17
                break
            if (op == 6 and mode == "cancelWrite") or (op == 5 and mode == "cancelRead"):
                signal()
                time.sleep(6)
            if op == 18 and reply[4] == 101 and int.from_bytes(reply[9:13], "big") == 0:
                if mode == "cancelRename":
                    signal()
                    time.sleep(0.35)
                if mode == "lostRename":
                    assert temporary.startswith(root + "/remote/.nspace-")
                    with open(temporary, "xb") as f: f.write(b"unrelated")
                    rc = 17
                    break
                if mode in ("cancelAfterCommit", "abnormalExit"):
                    send(reply)
                    # Closing stdin proves the channel consumed the correlated reply.
                    assert not sys.stdin.buffer.read(1)
                    if mode == "cancelAfterCommit":
                        signal()
                        time.sleep(6)
                    rc = 17
                    break
            send(reply)
    finally:
        proc.stdin.close()
        proc.wait(timeout=3)
    sys.exit(rc)
    """#
}
