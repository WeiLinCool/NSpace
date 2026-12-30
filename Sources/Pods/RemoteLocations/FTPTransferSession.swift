import Darwin
import Foundation

// Internal plumbing shared only by FTP and SFTP. One operation at a time per
// connection. Each operation owns its subprocess, including stderr and cleanup.
protocol FTPWire: Sendable {
    init(_ settings: RemoteSettings) throws
    func list(_ path: RemotePath, _ job: FTPJob) throws -> [RemoteEntry]
    func get(_ path: RemotePath, to output: FileHandle, _ job: FTPJob) throws
    func put(_ input: FileHandle, at path: RemotePath, _ job: FTPJob) throws
}

actor FTPTransferSession<Wire: FTPWire>: RemoteProvider {
    private let makeWire: @Sendable (RemoteSettings) throws -> Wire
    private var connected: Wire?
    private var active: (@Sendable () async -> Void)?
    private var generation = 0
    private var firstListing: [RemoteEntry]?

    init(makeWire: @escaping @Sendable (RemoteSettings) throws -> Wire = Wire.init) {
        self.makeWire = makeWire
    }

    func connect(_ settings: RemoteSettings) async throws {
        guard active == nil else { throw RemoteError.busy }
        connected = nil
        firstListing = nil
        let wire = try makeWire(settings)
        let attempt = generation
        let root = try await perform {
            try await FTPJob.run { try wire.list(.root, $0) }
        }
        try Task.checkCancellation()
        guard generation == attempt else { throw CancellationError() }
        connected = wire
        // RemoteSession reads the root immediately after connecting. Reuse that
        // exact snapshot once, without a second login or a persistent cache.
        firstListing = root
    }

    func disconnect() async {
        generation &+= 1
        connected = nil
        firstListing = nil
        await active?()
    }

    func list(_ directory: RemotePath) async throws -> [RemoteEntry] {
        guard let wire = connected else { throw RemoteError.notConnected }
        try Task.checkCancellation()
        let snapshot = firstListing
        firstListing = nil
        if directory.isRoot, let snapshot { return snapshot }
        return try await perform {
            try await FTPJob.run { try wire.list(directory, $0) }
        }
    }

    func download(_ path: RemotePath, to directory: URL) async throws -> URL {
        guard let wire = connected else { throw RemoteError.notConnected }
        firstListing = nil
        return try await perform {
            try await RemoteLocalFiles.download(path, to: directory) { temporary in
                try await FTPJob.run { job in
                    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    guard fd >= 0 else { throw RemoteError.localIO }
                    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    try wire.get(path, to: output, job)
                    try output.close()
                }
            }
        }
    }

    func upload(_ file: URL, to destination: RemotePath) async throws {
        _ = try await upload(file, to: destination) { wire, input, job in
            try wire.put(input, at: destination, job)
            return destination
        }
    }

    func upload(_ file: URL, to destination: RemotePath,
                using put: @escaping @Sendable (Wire, FileHandle, FTPJob) throws -> RemotePath) async throws -> RemotePath {
        guard let wire = connected else { throw RemoteError.notConnected }
        firstListing = nil
        guard !destination.isRoot else { throw RemoteError.invalidPath }
        return try await perform {
            try RemoteLocalFiles.validateUpload(file)
            return try await FTPJob.run { job in
                let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw RemoteError.localIO }
                let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? input.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                    throw RemoteError.invalidPath
                }
                return try put(wire, input, job)
            }
        }
    }

    private func perform<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        guard active == nil else { throw RemoteError.busy }
        try Task.checkCancellation()
        let task = Task { try await work() }
        active = { task.cancel(); _ = await task.result }
        defer { active = nil }
        do {
            return try await withTaskCancellationHandler { try await task.value }
                onCancel: { task.cancel() }
        } catch is CancellationError { throw CancellationError() }
        catch let error as RemoteError { throw error }
        catch { throw RemoteError.localIO }
    }
}

// Blocking pipe I/O runs on a utility queue, never an actor or a Swift executor.
// Only cancellation and timeout cross threads; the lock protects child + stop.
final class FTPJob: @unchecked Sendable {
    private let lock = NSLock()
    private var child: Process?
    private var stop: RemoteError?
    private var awaitingAcknowledgement = false

    // A failed transfer may need a fresh connection to delete its staging
    // file. Bound the entire cleanup even when the network has disappeared.
    static func cleanup(_ body: (FTPJob) throws -> Void) throws {
        let job = FTPJob()
        let timeout = DispatchWorkItem { job.interrupt(.timeout) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }
        try body(job)
    }

    static func run<T: Sendable>(_ body: @escaping @Sendable (FTPJob) throws -> T) async throws -> T {
        let job = FTPJob()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        try job.check()
                        do { return try body(job) }
                        catch RemoteError.outcomeUnknown { throw RemoteError.outcomeUnknown }
                        catch { try job.check(); throw error }
                    })
                }
            }
        } onCancel: { job.interrupt(.cancelled) }
    }

    func check() throws {
        if let error = lock.withLock({ stop }) {
            if error == .cancelled { throw CancellationError() }
            throw error
        }
    }

    // Once OPEN(EXCL) or RENAME has been sent, only a valid, correlated
    // response establishes ownership or commit. Drain it briefly on cancel.
    func confirmingMutation<T>(_ send: () throws -> T) throws -> T {
        try check()
        lock.withLock { awaitingAcknowledgement = true }
        defer { lock.withLock { awaitingAcknowledgement = false } }
        do { return try send() }
        // SFTPChannel checks cancellation before writing the request. After
        // that point a broken pipe or an invalid reply leaves an unknown result.
        catch is CancellationError { throw CancellationError() }
        catch let error as RemoteError where [.notFound, .permissionDenied, .unsupported].contains(error) {
            throw error
        }
        catch { throw RemoteError.outcomeUnknown }
    }

    private func interrupt(_ reason: RemoteError, for process: Process? = nil) {
        lock.withLock {
            if let process, process !== child { return }
            stop = reason
            guard let child, child.isRunning else { return }
            if reason == .cancelled, awaitingAcknowledgement {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard let self else { return }
                    self.lock.withLock {
                        if self.child === child, child.isRunning { child.terminate() }
                    }
                }
            } else { child.terminate() }
        }
    }

    func launch<T>(_ process: Process, timeout: Int = 45,
                   _ body: (DispatchSourceTimer) throws -> T) throws -> (T, Int32) {
        try check()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler { [weak self] in self?.interrupt(.timeout, for: process) }
        try lock.withLock {
            guard stop == nil else { throw CancellationError() }
            do { try process.run() } catch { throw RemoteError.unsupported }
            child = process
        }
        timer.schedule(deadline: .now() + .seconds(timeout))
        timer.resume()
        defer {
            timer.cancel()
            lock.withLock { child = nil }
        }
        let result = Result { try body(timer) }
        if case .failure = result, process.isRunning { process.terminate() }
        process.waitUntilExit()
        if case .failure(RemoteError.outcomeUnknown) = result { throw RemoteError.outcomeUnknown }
        if process.terminationStatus != 0 { try check() }
        return (try result.get(), process.terminationStatus)
    }
}

extension RemoteSettings {
    // Revalidate decoded components at the protocol boundary. No shell, option
    // syntax, userinfo, zone-ID or control characters in a destination host.
    func ftpAddress(for expected: RemoteKind) throws -> (host: String, base: RemotePath) {
        guard kind == expected, var host = endpoint.host, !host.isEmpty else {
            throw RemoteError.invalidSettings
        }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, host, &address) == 1 else { throw RemoteError.invalidSettings }
        } else {
            guard !host.hasPrefix("-"), host.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || $0 == 45 || $0 == 46 || $0 == 95
            }) else { throw RemoteError.invalidSettings }
        }
        return (host, try RemotePath(endpoint.path))
    }
}
