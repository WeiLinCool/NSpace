import Foundation
import NSpaceContracts
import Testing
@testable import RemoteLocations

@Suite struct FTPProviderTests {
    private func settings() throws -> RemoteSettings {
        let url = try #require(URL(string: "ftp://fixture.invalid:2121/root%20here/"))
        return try RemoteSettings(kind: .ftp, endpoint: url, username: "fixture-user",
                                  password: "only-a-fixture\"\\: %")
    }

    private func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nspace-uitest-ftp-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    @Test func systemCurlAcceptsRestrictedArgumentsWithoutConnecting() throws {
        let settings = try settings()
        let curl = try FTPCurl(settings: settings)
        let path = try RemotePath("/root here/[x] #?;type=a %中文")
        let args = try curl.arguments(.download(path, .nullDevice))
        #expect(args.first == "--disable")
        #expect(args.contains("--ssl-reqd"))
        #expect(args.contains("--ftp-skip-pasv-ip"))
        #expect(args.contains("--globoff"))
        #expect(!args.contains("--insecure"))
        #expect(!args.contains("--cacert"))
        #expect(args.last == "ftp://fixture.invalid:2121//root%20here/%5Bx%5D%20%23%3F%3Btype%3Da%20%25%E4%B8%AD%E6%96%87")
        #expect(!args.joined().contains(settings.username))
        #expect(!args.joined().contains(settings.password))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        // Validate every switch, without handing curl a hostname or credentials.
        process.arguments = Array(args.dropLast(2)) + ["--version"]
        process.environment = ["LC_ALL": "C"]
        let config = Pipe()
        try config.fileHandleForWriting.close()
        process.standardError = config.fileHandleForReading
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(throws: RemoteError.invalidSettings) {
            try FTPWireClient(RemoteSettings(kind: .ftp, endpoint: settings.endpoint, username: "foo:bar"))
        }
        #expect(throws: RemoteError.invalidSettings) {
            try FTPWireClient(RemoteSettings(kind: .ftp, endpoint: settings.endpoint, password: "fixture"))
        }
    }

    @Test func machineListingDoesNotParsePathsAsCommands() throws {
        let lines = "type=cdir; .\r\nType=pdir; ..\r\nType=dir; sub\r\n" +
            "type=file;size=0;modify=20261202123456.123;  空 白;#\r\ntype=OS.unix=slink; link\r\n"
        let parsed = try FTPListing(Data(lines.utf8))
        #expect(parsed.items.count == 3)
        #expect(parsed["sub"]?.type == "dir")
        #expect(parsed[" 空 白;#"]?.size == 0)
        #expect(parsed[" 空 白;#"]?.modified != nil)
        #expect(parsed["link"]?.type != "file")
        for invalid in ["type=file; ../outside", "type=dir; %2e%2e", "type=file; x\rDELE name",
                        "type=file; a\ntype=file; a", "size=3; x", "type=file;size=-1; x",
                        "type=dir;type=file; a", "unparseable"] {
            #expect(throws: RemoteError.self) { try FTPListing(Data(invalid.utf8)) }
        }
        #expect(throws: RemoteError.invalidResponse) { try FTPListing(Data([0xff])) }
    }

    @Test func controlUpgradeRequiresPositiveReplyAndNoPlaintextSuffix() throws {
        var hello = FTPGreeting()
        #expect(try hello.consume(Data("220-hello\r\nbanner\r\n22".utf8)) == nil)
        #expect(try hello.consume(Data("0 ready\r\n".utf8)) == .authenticate)
        var deny = hello
        #expect(throws: RemoteError.unsupported) { try deny.consume(Data("550 refused\r\n".utf8)) }
        var extra = hello
        #expect(throws: RemoteError.invalidResponse) {
            try extra.consume(Data("234 go\r\n230 premature\r\n".utf8))
        }
        #expect(try hello.consume(Data("23".utf8)) == nil)
        #expect(try hello.consume(Data("4 go\r\n".utf8)) == .encrypt)
        var oversized = Data(repeating: 65, count: 65_537)
        #expect(throws: RemoteError.invalidResponse) { try FTPReply.take(from: &oversized) }
    }

    @Test func unicodeNamesAndParentKeepExactBytesAcrossCommandsAndListings() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("input")
        let server = FixtureFTP(.unicode)
        let provider = server.provider()
        let config = try settings()
        try await provider.connect(config)
        let folder = try RemotePath("café")
        let names = ["é #;type=a %20", "e\u{301} #;type=a %20", "\u{301}leading"]
        let curl = try FTPCurl(settings: config)
        for (index, name) in names.enumerated() {
            let path = try folder.appending(name)
            let payload = Data(repeating: UInt8(index), count: index * 100)
            try payload.write(to: input)
            try await provider.upload(input, to: path)
            #expect(server.contents("café/" + name) == payload)
            let absolute = try curl.base.appending(folder.name).appending(name)
            let args = try curl.arguments(.download(absolute, .nullDevice))
            let url = try #require(args.last)
            #expect(url.utf8.allSatisfy { $0 < 128 })
            let decoded = try #require(url.removingPercentEncoding)
            #expect(decoded.utf8.elementsEqual(("ftp://fixture.invalid:2121/" + absolute.path).utf8))
            let local = dir.appendingPathComponent("download-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            let output = try await provider.download(path, to: local)
            #expect(try Data(contentsOf: output) == payload)
        }
        let listing = try await provider.list(folder)
        #expect(Set(listing.map { Data($0.name.utf8) }) == Set(names.map { Data($0.utf8) }))
        await provider.disconnect()
    }

    @Test func roundTripAndConflictsIncludingLinkAndZeroSize() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("input")
        let content = Data((0..<70_009).map { UInt8(truncatingIfNeeded: $0) })
        try content.write(to: input)
        let server = FixtureFTP()
        let provider = server.provider()
        try await provider.connect(settings())
        let entries = try await provider.list(.root)
        #expect(Set(entries.map(\.name)) == ["empty", "sub", "keep"])
        #expect(entries.first(where: { $0.name == "sub" })?.isDirectory == true)
        let path = try RemotePath("sub/空 白 #?.bin")
        try await provider.upload(input, to: path)
        let listing = try await provider.list(path.parent)
        #expect(listing.map(\.path) == [path])
        #expect(listing.first?.size == Int64(content.count))
        let downloaded = try await provider.download(path, to: dir)
        #expect(try Data(contentsOf: downloaded) == content)
        await #expect(throws: RemoteError.conflict) { try await provider.download(path, to: dir) }
        for name in ["sub", "empty", "link", path.path] {
            await #expect(throws: RemoteError.conflict) { try await provider.upload(input, to: RemotePath(name)) }
        }
        await #expect(throws: RemoteError.invalidPath) { try await provider.list(RemotePath("link")) }
        await #expect(throws: RemoteError.notFound) { try await provider.list(RemotePath("missing")) }
        await provider.disconnect()
        await #expect(throws: RemoteError.notConnected) { try await provider.list(.root) }
    }

    @Test func refusalAndUncertainResultsNeverDeleteOrFallBackToSTOR() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("input")
        try Data([7]).write(to: input)
        let path = try RemotePath("new")
        for mode in [FixtureFTP.Mode.overwrites, .denyPrivate, .denied, .missingName, .wrongDirectory,
                     .unexpectedName, .existing, .interrupted, .noDataTLS, .lostCompletion] {
            let server = FixtureFTP(mode)
            let provider = server.provider()
            try await provider.connect(settings())
            let refused = [FixtureFTP.Mode.overwrites, .denyPrivate, .denied].contains(mode)
            let expected = refused ? RemoteError.unsupported : .outcomeUnknown
            await #expect(throws: expected) { try await provider.upload(input, to: path) }
            #expect(server.commands.suffix(1) == ["STOU"])
            #expect(!server.commands.contains(where: { ["STOR", "DELE", "RNFR", "RNTO"].contains($0) }))
            #expect(server.contents("keep") == Data([8]))
            #expect(server.received == ([.interrupted, .lostCompletion].contains(mode) ? 1 : 0))
            #expect(!server.sentBeforeTLS)
            await provider.disconnect()
        }
    }

    @Test func protectionAndAuthenticationFailuresPrecedeStore() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("input")
        try Data([7]).write(to: input)
        let cases: [(FixtureFTP.Mode, RemoteError)] = [
            (.noControlTLS, .unsupported), (.badCredentials, .authentication),
            (.plainData, .unsupported), (.badPassive, .invalidResponse)
        ]
        for (mode, error) in cases {
            let server = FixtureFTP(mode)
            let provider = server.provider()
            try await provider.connect(settings())
            await #expect(throws: error) { try await provider.upload(input, to: RemotePath("new")) }
            #expect(!server.commands.contains("STOU"))
            #expect(!server.sentBeforeTLS)
            #expect(server.received == 0)
            if mode == .noControlTLS { #expect(server.commands.isEmpty) }
            await provider.disconnect()
        }
    }

    @Test func uniqueNameReportedOnLateConflictAndNoOverwrite() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("input")
        let bytes = Data((0..<70_009).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: file)
        let server = FixtureFTP(.lateConflict)
        let provider = server.provider()
        try await provider.connect(settings())
        let actual = try await provider.uploadNamed(file, to: RemotePath("new"))
        #expect(actual == (try RemotePath("new.1")))
        #expect(server.contents("new") == Data([8]))
        #expect(server.contents("new.1") == bytes)
        #expect(server.received == bytes.count)
        #expect(server.commands == ["USER", "PASS", "PBSZ", "PROT", "TYPE", "CWD", "EPSV", "STOU"])
        #expect(!server.sentBeforeTLS)
        let copy = try await provider.download(actual, to: dir)
        #expect(try Data(contentsOf: copy) == bytes)
        await provider.disconnect()
    }

    @Test func cancellingAnInFlightStorePreservesUncertainResult() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("input")
        try Data(repeating: 1, count: 70_001).write(to: file)
        let server = FixtureFTP(.pause)
        let provider = server.provider()
        let session = RemoteSession(provider: provider)
        _ = try await session.connect(settings())
        let node = RemoteTransferNode(session: session, transfer: .upload(file, to: .root))
        let context = NodeContext(operationID: UUID(), report: { _ in }, resolveConflicts: { _ in nil })
        let task = Task { try await node.execute(node.spec, context: context) }
        for _ in 0..<200 where server.received == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(server.received > 0)
        task.cancel()
        await #expect(throws: RemoteError.outcomeUnknown) { try await task.value }
        #expect(!server.commands.contains("DELE"))
        #expect(server.contents("keep") == Data([8]))
        await session.disconnect()
        try await provider.connect(settings())
        #expect(try await provider.list(.root).contains(where: { $0.name == "input" }))
        await provider.disconnect()
    }

    @Test func truncationDoesNotPublishLocalDataAndAuthFailureDisconnects() async throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = FixtureFTP(.truncated).provider()
        try await provider.connect(settings())
        await #expect(throws: RemoteError.invalidResponse) {
            try await provider.download(RemotePath("empty"), to: dir)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        let denied = FixtureFTP(.badLogin).provider()
        await #expect(throws: RemoteError.authentication) { try await denied.connect(settings()) }
        await #expect(throws: RemoteError.notConnected) { try await denied.list(.root) }
    }
}

// Exercise the real parser and upload state machine with two injected streams.
// Keys are bytes, so a normalization error cannot hide behind String equality.
private final class FixtureFTP: @unchecked Sendable {
    enum Mode {
        case normal, overwrites, denyPrivate, denied, lateConflict, interrupted, truncated, badLogin
        case noControlTLS, badCredentials, plainData, badPassive
        case missingName, wrongDirectory, unexpectedName, existing, noDataTLS, lostCompletion, pause, unicode
    }
    let mode: Mode
    private let lock = NSLock()
    private var files = [Data("/root here/empty".utf8): Data(), Data("/root here/keep".utf8): Data([8])]
    private var verbs = [String]()
    private var payloadBytes = 0
    private var early = false
    var commands: [String] { lock.withLock { verbs } }
    var received: Int { lock.withLock { payloadBytes } }
    var sentBeforeTLS: Bool { lock.withLock { early } }
    init(_ mode: Mode = .normal) { self.mode = mode }

    func contents(_ name: String) -> Data? { lock.withLock { files[Data(("/root here/" + name).utf8)] } }

    func provider() -> FTPProvider {
        FTPProvider { settings in
            var wire = try FTPWireClient(settings)
            wire.send = self.send
            wire.store.connect = { job in Stream(self, job: job) }
            return wire
        }
    }

    private func send(_ request: FTPRequest, _ job: FTPJob) throws -> Data {
        try job.check()
        return try lock.withLock {
            switch request {
            case .list(let path):
                if mode == .badLogin { throw RemoteError.authentication }
                guard ["/root here", "/root here/sub", "/root here/café"].contains(path.path) else {
                    throw RemoteError.invalidPath
                }
                var text = path.path == "/root here" ? "type=dir; sub\r\ntype=OS.unix=slink; link\r\n" : ""
                if mode == .unicode && path.path == "/root here" { text += "type=dir; café\r\n" }
                for (key, bytes) in files {
                    let prefix = Data((path.path + "/").utf8)
                    guard key.starts(with: prefix), !key.dropFirst(prefix.count).contains(47) else { continue }
                    let name = String(decoding: key.dropFirst(prefix.count), as: UTF8.self)
                    text += "type=file;size=\(bytes.count); \(name)\r\n"
                }
                return Data(text.utf8)
            case .download(let path, let output):
                guard let data = files[Data(path.path.utf8)] else { throw RemoteError.notFound }
                try output.write(contentsOf: mode == .truncated ? Data([1]) : data)
                return Data()
            }
        }
    }

    private final class Stream: FTPProtectedStream {
        let owner: FixtureFTP
        let job: FTPJob
        let control: Stream?
        var tls = false
        var folder = ""
        var selected = Data()
        var reply = Data()

        init(_ owner: FixtureFTP, job: FTPJob, control: Stream? = nil) {
            self.owner = owner
            self.job = job
            self.control = control
        }
        func ready() throws {
            if control == nil && owner.mode == .noControlTLS { throw RemoteError.unsupported }
            if control != nil && owner.mode == .noDataTLS { throw RemoteError.network }
            tls = true
        }
        func passive(port: UInt16) throws -> any FTPProtectedStream {
            guard port == 40123 else { throw RemoteError.invalidResponse }
            return Stream(owner, job: job, control: self)
        }
        func send(_ bytes: Data) throws {
            if !tls { owner.lock.withLock { owner.early = true } }
            if let control {
                try owner.lock.withLock {
                    guard owner.files[control.selected] != nil else { throw RemoteError.invalidResponse }
                    owner.payloadBytes += bytes.count
                    owner.files[control.selected]?.append(bytes)
                }
                if owner.mode == .interrupted { throw RemoteError.network }
                if owner.mode == .pause {
                    for _ in 0..<400 { try job.check(); Thread.sleep(forTimeInterval: 0.01) }
                }
                return
            }
            guard bytes.suffix(2) == Data([13, 10]) else { throw RemoteError.invalidResponse }
            let command = bytes.dropLast(2)
            let verb = String(decoding: command.prefix(while: { $0 != 32 }), as: UTF8.self)
            let argument = String(decoding: command.dropFirst(verb.utf8.count + 1), as: UTF8.self)
            let line: String = try owner.lock.withLock {
                owner.verbs.append(verb)
                switch verb {
                case "USER": return "331 pass"
                case "PASS": return owner.mode == .badCredentials ? "530 denied" : "230 accepted"
                case "PROT" where owner.mode == .plainData: return "534 denied"
                case "PBSZ" where argument == "0", "PROT" where argument == "P", "TYPE" where argument == "I":
                    return "200 ok"
                case "CWD": folder = argument; return "250 ok"
                case "EPSV" where owner.mode == .badPassive: return "229 Bad endpoint (|1|other|40123|)"
                case "EPSV": return "229 Entering Extended Passive Mode (|||40123|)"
                case "STOU":
                    switch owner.mode {
                    case .overwrites: return "502 unavailable"
                    case .denied, .denyPrivate: return "550 denied"
                    case .missingName: return "150 opening data"
                    case .wrongDirectory: return "150 FILE: /outside/file"
                    case .unexpectedName: return "150 FILE: something-else"
                    case .existing: return "150 FILE: keep"
                    default: break
                    }
                    var name = argument
                    if owner.mode == .lateConflict {
                        owner.files[Data((folder + "/" + name).utf8)] = Data([8])
                        name += ".1"
                    }
                    selected = Data((folder + "/" + name).utf8)
                    guard owner.files[selected] == nil else { return "550 occupied" }
                    owner.files[selected] = Data()
                    return "150 FILE: " + folder + "/" + name
                case "RNTO":
                    // The original P0: only hidden-target renames fail. A
                    // public-target rename would clobber a concurrent writer.
                    if owner.mode == .denyPrivate && argument.contains("/.nspace-") { return "550 denied" }
                    owner.files[Data("/root here/keep".utf8)] = Data()
                    return "250 ok"
                default: throw RemoteError.unsupported
                }
            }
            reply = Data((line + "\r\n").utf8)
        }
        func receive() throws -> Data {
            guard !reply.isEmpty else { throw RemoteError.network }
            let part = Data(reply.prefix(3))
            reply.removeFirst(part.count)
            return part
        }
        func finish() throws {
            if owner.mode != .lostCompletion { control?.reply = Data("226 complete\r\n".utf8) }
        }
        func cancel() {}
    }
}
