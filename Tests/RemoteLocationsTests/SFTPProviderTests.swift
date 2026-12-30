import Foundation
import Testing
@testable import RemoteLocations

@Suite struct SFTPProviderTests {
    private func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-sftp-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    private func settings(_ folder: URL) throws -> RemoteSettings {
        var parts = URLComponents()
        parts.scheme = "sftp"
        parts.host = "fixture.invalid"
        // URL.resolvingSymlinksInPath() re-abbreviates /private/var as /var
        // on macOS. Use the physical path because the provider rejects links.
        let actual = try #require(realpath(folder.path, nil))
        defer { free(actual) }
        parts.path = String(cString: actual)
        return try RemoteSettings(kind: .sftp, endpoint: #require(parts.url), username: "fixture")
    }

    // No SSH daemon, user config, authentication, key files or sockets. Speak
    // actual SFTP v3 to Apple's OpenSSH subsystem over anonymous pipes.
    private func provider(at root: URL, options: [String] = []) -> SFTPProvider {
        SFTPProvider { settings in
            var wire = try SFTPWire(settings)
            wire.subsystem = {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/libexec/sftp-server")
                process.currentDirectoryURL = root
                process.arguments = ["-e", "-l", "ERROR", "-d", root.path] + options
                process.environment = ["LC_ALL": "C"]
                return process
            }
            return wire
        }
    }

    @Test func opensshRoundTripUsesDecodedLiteralNamesAndExclusiveWrites() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("remote files")
        let nested = remote.appendingPathComponent("资料")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("input")
        let bytes = Data((0..<98_321).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: source)
        let provider = provider(at: root)
        let target = try RemotePath("/资料/- [*] ' \" $() ; 100% #.bin")
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
        try await provider.connect(settings(remote))
        let entries = try await provider.list(.root)
        #expect(entries.count == 1)
        #expect(entries.first?.path == target.parent)
        #expect(entries.first?.isDirectory == true)
        try await provider.upload(source, to: target)
        let files = try await provider.list(target.parent)
        #expect(files.count == 1)
        #expect(files.first?.name == target.name)
        #expect(files.first?.size == Int64(bytes.count))
        #expect(files.first?.modified != nil)
        let copy = try await provider.download(target, to: root)
        #expect(try Data(contentsOf: copy) == bytes)
        try Data().write(to: source)
        await #expect(throws: RemoteError.conflict) { try await provider.upload(source, to: target) }
        await #expect(throws: RemoteError.conflict) { try await provider.download(target, to: root) }
        #expect(try Data(contentsOf: nested.appendingPathComponent(target.name)) == bytes)
        let empty = try RemotePath("empty")
        try await provider.upload(source, to: empty)
        await #expect(throws: RemoteError.conflict) { try await provider.upload(source, to: empty) }
        let downloaded = try await provider.download(empty, to: root)
        #expect(try Data(contentsOf: downloaded).isEmpty)
        await provider.disconnect()
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
    }

    @Test func linksMissingObjectsAndServerDenial() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("remote")
        let folder = remote.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("input")
        try Data([1, 2]).write(to: file)
        for (name, destination) in [("link", file), ("escape", root), ("broken", root.appendingPathComponent("missing"))] {
            try FileManager.default.createSymbolicLink(at: remote.appendingPathComponent(name),
                                                       withDestinationURL: destination)
        }
        let provider = provider(at: root)
        try await provider.connect(settings(remote))
        let entries = try await provider.list(.root)
        #expect(entries.map(\.name) == ["folder"])
        for name in ["link", "escape", "broken", "folder"] {
            await #expect(throws: RemoteError.conflict) { try await provider.upload(file, to: RemotePath(name)) }
        }
        await #expect(throws: RemoteError.invalidPath) { try await provider.list(RemotePath("escape")) }
        await #expect(throws: RemoteError.invalidPath) {
            try await provider.upload(file, to: RemotePath("/escape/written"))
        }
        await #expect(throws: RemoteError.invalidPath) {
            try await provider.download(RemotePath("link"), to: root)
        }
        await #expect(throws: RemoteError.notFound) {
            try await provider.download(RemotePath("missing"), to: root)
        }
        // Refusal both before opening a staging file and at final rename.
        for options in [["-R"], ["-P", "rename"]] {
            let denied = self.provider(at: root, options: options)
            try await denied.connect(settings(remote))
            await #expect(throws: RemoteError.permissionDenied) {
                try await denied.upload(file, to: RemotePath("new"))
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: remote.path).count == 4)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["input", "remote"])
    }

    @Test func subsystemRoundTripsBothUnicodeSpellingsAsBytes() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("remote %20")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: false)
        let input = root.appendingPathComponent("input")
        let provider = provider(at: root)
        try await provider.connect(settings(remote))
        // APFS treats the two spellings as the same name. Distinct suffixes
        // let us check the bytes returned by READDIR without a local collision.
        for name in ["é-1.bin", "e\u{301}-2.bin"] {
            let bytes = Data(name.utf8)
            try bytes.write(to: input)
            let target = try RemotePath.root.appending(name)
            try await provider.upload(input, to: target)
            let listing = try await provider.list(.root)
            #expect(listing.contains { $0.name.utf8.elementsEqual(name.utf8) })
            let output = try await provider.download(target, to: root)
            #expect(try Data(contentsOf: output) == bytes)
        }
        await provider.disconnect()
    }

    @Test func requiresKnownHostAndNoninteractivePublicKey() throws {
        let url = try #require(URL(string: "sftp://example.invalid:2222/data/"))
        let wire = try SFTPWire(RemoteSettings(kind: .sftp, endpoint: url, username: "fixture"))
        #expect(wire.subsystem().executableURL?.path == "/usr/bin/ssh")
        #expect(wire.arguments.suffix(3) == ["--", "example.invalid", "sftp"])
        for flag in ["-oStrictHostKeyChecking=yes", "-oBatchMode=yes", "-oPreferredAuthentications=publickey",
                     "-oUpdateHostKeys=no", "-s", "2222", "/dev/null"] {
            #expect(wire.arguments.contains(flag))
        }
        for user in ["-oProxyCommand=bad", "user@another", "one two", "x%h", "é"] {
            #expect(throws: RemoteError.invalidSettings) {
                try SFTPWire(RemoteSettings(kind: .sftp, endpoint: url, username: user))
            }
        }
        #expect(try SFTPWire(RemoteSettings(kind: .sftp, endpoint: url)).arguments.contains("-l") == false)
        #expect(throws: RemoteError.invalidSettings) {
            try SFTPWire(RemoteSettings(kind: .sftp, endpoint: url, password: "fixture"))
        }
        var packet = SFTPPacket(Data([255, 255, 255, 255]))
        #expect(throws: RemoteError.invalidResponse) { try packet.readBytes() }
        var short = SFTPPacket(Data([1]))
        #expect(throws: RemoteError.invalidResponse) { try short.attributes() }
    }

    @Test func sshFailuresAreClassifiedWithoutExposingDiagnostics() async throws {
        let endpoint = try #require(URL(string: "sftp://fixture.invalid"))
        let settings = try RemoteSettings(kind: .sftp, endpoint: endpoint)
        let messages: [(String, RemoteError)] = [
            ("Host key verification failed.", .hostKey),
            ("REMOTE HOST IDENTIFICATION HAS CHANGED!", .hostKey),
            ("Permission denied (publickey).", .authentication),
            ("Connection timed out", .timeout),
            ("subsystem request failed on channel 0", .unsupported)
        ]
        for (message, expected) in messages {
            let provider = SFTPProvider { settings in
                var wire = try SFTPWire(settings)
                wire.subsystem = {
                    // Feed only a fixed diagnostic to the real stderr pipe.
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/awk")
                    process.arguments = [#"BEGIN { print ARGV[1] > "/dev/stderr"; exit 1 }"#, message]
                    return process
                }
                return wire
            }
            await #expect(throws: expected) { try await provider.connect(settings) }
            await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
        }
    }

    @Test(arguments: [true, false])
    func cancellationInterruptsBlockedPipe(disconnect: Bool) async throws {
        let endpoint = try #require(URL(string: "sftp://fixture.invalid"))
        let settings = try RemoteSettings(kind: .sftp, endpoint: endpoint)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let provider = SFTPProvider { settings in
            var wire = try SFTPWire(settings)
            wire.subsystem = {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sleep")
                process.arguments = ["15"]
                signal.yield(())
                return process
            }
            return wire
        }
        let task = Task { try await provider.connect(settings) }
        for await _ in started { break }
        try await Task.sleep(for: .milliseconds(100))
        await #expect(throws: RemoteError.busy) { try await provider.connect(settings) }
        let start = ContinuousClock.now
        if disconnect { await provider.disconnect() } else { task.cancel() }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(start.duration(to: .now) < .seconds(4))
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
    }
}
