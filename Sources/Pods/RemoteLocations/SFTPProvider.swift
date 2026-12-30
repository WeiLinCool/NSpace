import Darwin
import Foundation

typealias SFTPProvider = FTPTransferSession<SFTPWire>

struct SFTPWire: FTPWire {
    private let base: RemotePath
    let arguments: [String]
    // Tests substitute the system's local sftp-server over the same pipes.
    var subsystem: @Sendable () -> Process

    init(_ settings: RemoteSettings) throws {
        let (host, base) = try settings.ftpAddress(for: .sftp)
        self.base = base
        let user = settings.username
        guard settings.password.isEmpty, settings.token.isEmpty,
              user.utf8.first != 45, !user.utf8.contains(64), !user.utf8.contains(37),
              // Process uses the file-system representation for argv. Never
              // silently authenticate with a differently normalized login.
              user.utf8.elementsEqual(user.decomposedStringWithCanonicalMapping.utf8),
              user.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw RemoteError.invalidSettings
        }

        // Ignore config hooks (ProxyCommand, Match exec, LocalCommand, forwarding).
        // Authenticate only with the agent or a key. Unknown/changed hosts fail:
        // no trust prompt, automatic enrollment or known_hosts updates.
        var args = ["-F", "/dev/null", "-T", "-s",
                    "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no",
                    "-oPreferredAuthentications=publickey", "-oClearAllForwardings=yes",
                    "-oConnectTimeout=15", "-oServerAliveInterval=10", "-oServerAliveCountMax=3",
                    "-oLogLevel=ERROR", "-p", String(settings.endpoint.port ?? 22)]
        if !user.isEmpty { args += ["-l", user] }
        if let key = settings.identityFile {
            guard key.isFileURL, key.baseURL == nil, (key.host ?? "").isEmpty,
                  key.path.hasPrefix("/"), !key.path.contains("%"), !key.path.contains("${"),
                  key.path.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw RemoteError.invalidSettings
            }
            try RemoteLocalFiles.validateUpload(key)
            args += ["-oIdentitiesOnly=yes", "-i", key.path]
        }
        args += ["--", host, "sftp"]
        arguments = args
        let command = args
        subsystem = {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = command
            var environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
            environment["SSH_AUTH_SOCK"] = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
            process.environment = environment
            return process
        }
    }

    private func session<T>(_ job: FTPJob, _ work: (SFTPChannel) throws -> T) throws -> T {
        let process = subsystem()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw RemoteError.localIO }
        let diagnostics = SFTPDiagnostics()
        let result: T
        let status: Int32
        do {
            (result, status) = try job.launch(process) { timer in
                diagnostics.drain(errors.fileHandleForReading)
                defer { try? writer.close() }
                let channel = try SFTPChannel(input: writer, output: output.fileHandleForReading,
                                              timer: timer, job: job)
                return try work(channel)
            }
        } catch RemoteError.network {
            throw diagnostics.failure()
        }
        guard status == 0 else { throw diagnostics.failure() }
        return result
    }

    private func absolute(_ path: RemotePath) -> String {
        "/" + (base.components + path.components).joined(separator: "/")
    }

    // Do not follow links, even when called with a path that never came from list().
    private func checkDirectory(_ path: RemotePath, on channel: SFTPChannel) throws {
        var prefix = ""
        for component in base.components + path.components {
            prefix += "/" + component
            guard try channel.attributes(.lstat, Data(prefix.utf8)).directory else {
                throw RemoteError.invalidPath
            }
        }
    }

    func list(_ path: RemotePath, _ job: FTPJob) throws -> [RemoteEntry] {
        try session(job) { channel in
            try checkDirectory(path, on: channel)
            let handle = try channel.handle(.opendir) { $0.string(absolute(path)) }
            var entries = [RemoteEntry]()
            var total = 0
            var byteCount = 0
            while var reply = try channel.request(.readdir, .name, { $0.bytes(handle) }) {
                let count = Int(try reply.read(UInt32.self))
                total += count
                byteCount += reply.data.count
                guard count > 0, total <= 100_000, byteCount <= 32 * 1024 * 1024 else {
                    throw RemoteError.invalidResponse
                }
                for _ in 0..<count {
                    let name = try reply.name()
                    _ = try reply.readBytes() // longname is untrusted display text
                    let info = try reply.attributes()
                    guard name != ".", name != "..", info.directory || info.regular,
                          let child = try? path.appending(name) else { continue }
                    entries.append(RemoteEntry(path: child, isDirectory: info.directory,
                                               size: info.size, modified: info.modified))
                }
            }
            try channel.command(.close) { $0.bytes(handle) }
            return entries
        }
    }

    func get(_ path: RemotePath, to output: FileHandle, _ job: FTPJob) throws {
        try session(job) { channel in
            try checkDirectory(path.parent, on: channel)
            let file = absolute(path)
            guard try channel.attributes(.lstat, Data(file.utf8)).regular else { throw RemoteError.invalidPath }
            let handle = try channel.handle(.open) { p in
                p.string(file)
                p.uint(1) // READ
                p.uint(0)
            }
            let info = try channel.attributes(.fstat, handle)
            guard info.regular else { throw RemoteError.invalidPath }
            var offset: UInt64 = 0
            while var reply = try channel.request(.read, .data, { p in
                p.bytes(handle)
                p.uint64(offset)
                p.uint(32_768)
            }) {
                let block = try reply.readBytes()
                guard !block.isEmpty, block.count <= 32_768 else { throw RemoteError.invalidResponse }
                offset += UInt64(block.count)
                if let size = info.size, offset > size { throw RemoteError.invalidResponse }
                try output.write(contentsOf: block)
            }
            try channel.command(.close) { $0.bytes(handle) }
            if let size = info.size, offset != size { throw RemoteError.invalidResponse }
        }
    }

    private func ensureAbsent(_ file: String, on channel: SFTPChannel) throws {
        do {
            _ = try channel.attributes(.lstat, Data(file.utf8))
            throw RemoteError.conflict
        } catch RemoteError.notFound { }
    }

    func put(_ input: FileHandle, at path: RemotePath, _ job: FTPJob) throws {
        let temporary = absolute(try path.parent.appending(".nspace-" + UUID().uuidString))
        let destination = absolute(path)
        enum State { case pending, owned, committed }
        var state = State.pending
        var acknowledged: UInt64 = 0
        var attempted: UInt64 = 0
        var source = stat()
        guard fstat(input.fileDescriptor, &source) == 0, source.st_size >= 0 else { throw RemoteError.localIO }
        do {
            try session(job) { channel in
                try checkDirectory(path.parent, on: channel)
                try ensureAbsent(destination, on: channel)
                let handle = try job.confirmingMutation {
                    try channel.handle(.open) { p in
                        p.string(temporary)
                        p.uint(2 | 8 | 32) // WRITE | CREAT | EXCL, never TRUNC
                        p.uint(4)
                        p.uint(0o600)
                    }
                }
                state = .owned
                try job.check()
                while let block = try input.read(upToCount: 32_768), !block.isEmpty {
                    attempted = acknowledged + UInt64(block.count)
                    guard attempted <= UInt64(source.st_size) else { throw RemoteError.localIO }
                    try channel.command(.write) { p in
                        p.bytes(handle)
                        p.uint64(acknowledged)
                        p.bytes(block)
                    }
                    acknowledged = attempted
                }
                guard acknowledged == source.st_size else { throw RemoteError.localIO }
                try channel.command(.close) { $0.bytes(handle) }
                try ensureAbsent(destination, on: channel)
                // v3 RENAME must fail if the target exists. Never use the
                // posix-rename extension, which deliberately overwrites it.
                do {
                    try job.confirmingMutation {
                        try channel.command(.rename) { $0.string(temporary); $0.string(destination) }
                    }
                } catch RemoteError.permissionDenied {
                    try ensureAbsent(destination, on: channel)
                    throw RemoteError.permissionDenied
                }
                state = .committed
            }
        } catch {
            // SSH exit status and cancellation during teardown cannot undo a
            // positive RENAME acknowledgement. A lost reply proves neither
            // ownership nor failure, so never unlink by a guessed path.
            if state == .committed { return }
            if error as? RemoteError == .outcomeUnknown { throw RemoteError.outcomeUnknown }
            guard state == .owned else { throw error }
            do {
                try FTPJob.cleanup { cleanup in
                    try session(cleanup) { channel in
                        try checkDirectory(path.parent, on: channel)
                        let info: SFTPAttributes
                        do { info = try channel.attributes(.lstat, Data(temporary.utf8)) }
                        catch RemoteError.notFound { return }
                        guard info.regular, let size = info.size, size >= acknowledged,
                              size <= attempted else { throw RemoteError.outcomeUnknown }
                        try channel.verifyStagingFile(temporary, size: size, source: input)
                        try channel.command(.remove) { $0.string(temporary) }
                    }
                }
            } catch { throw RemoteError.outcomeUnknown }
            throw error
        }
    }
}

private extension SFTPChannel {
    // Reconnecting loses the server handle. EXCL established ownership, but a
    // different client might have replaced that path meanwhile. Require the
    // expected bytes as well, within the same bounded cleanup deadline.
    func verifyStagingFile(_ name: String, size: Int64, source: FileHandle) throws {
        let handle = try handle(.open) { p in
            p.string(name)
            p.uint(1)
            p.uint(0)
        }
        let attributes = try attributes(.fstat, handle)
        guard attributes.regular, attributes.size == size else { throw RemoteError.outcomeUnknown }
        try source.seek(toOffset: 0)
        var offset: UInt64 = 0
        while offset < size {
            let amount = min(32_768, UInt64(size) - offset)
            guard var response = try request(.read, .data, { p in
                p.bytes(handle)
                p.uint64(offset)
                p.uint(UInt32(amount))
            }) else { throw RemoteError.outcomeUnknown }
            let block = try response.readBytes()
            guard !block.isEmpty, block.count <= amount,
                  try source.read(upToCount: block.count) == block else { throw RemoteError.outcomeUnknown }
            offset += UInt64(block.count)
        }
        try command(.close) { $0.bytes(handle) }
        let final = try self.attributes(.lstat, Data(name.utf8))
        guard final.regular, final.size == size, final.modified == attributes.modified else {
            throw RemoteError.outcomeUnknown
        }
    }
}

// Drain concurrently so a noisy peer cannot deadlock either pipe. Keep only a
// bounded prefix for classification, never include peer text in a thrown error.
private final class SFTPDiagnostics: @unchecked Sendable {
    private let done = DispatchGroup()
    private var prefix = Data()

    func drain(_ pipe: FileHandle) {
        DispatchQueue.global(qos: .utility).async(group: done) {
            while let data = try? pipe.read(upToCount: 4096), !data.isEmpty {
                self.prefix.append(data.prefix(8192 - self.prefix.count))
            }
        }
    }

    func failure() -> RemoteError {
        done.wait()
        let message = String(decoding: prefix, as: UTF8.self).lowercased()
        if message.contains("host key") || message.contains("host identification") { return .hostKey }
        if message.contains("permission denied") || message.contains("load key") { return .authentication }
        if message.contains("timed out") { return .timeout }
        if message.contains("subsystem request failed") { return .unsupported }
        return .network
    }
}
