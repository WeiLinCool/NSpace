import Foundation
import Network
import Security

/// The only permitted plaintext exchange on the control connection.
struct FTPGreeting {
    enum Action { case authenticate, encrypt }
    private var awaitingTLS = false
    private var pending = Data()

    mutating func consume(_ bytes: Data) throws -> Action? {
        pending.append(bytes)
        guard let reply = try FTPReply.take(from: &pending) else { return nil }
        guard pending.isEmpty else { throw RemoteError.invalidResponse }
        if awaitingTLS {
            guard reply.code == 234 else { throw RemoteError.unsupported }
            return .encrypt
        }
        guard reply.code == 220 else { throw RemoteError.unsupported }
        awaitingTLS = true
        return .authenticate
    }
}

/// The connection cannot become ready until the AUTH TLS upgrade and the
/// system-verified handshake above this framer have both completed.
private final class FTPUpgrade: NWProtocolFramerImplementation {
    static let label = "FTPS explicit TLS"
    private var greeting = FTPGreeting()

    required init(framer: NWProtocolFramer.Instance) {}
    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while true {
            var bytes = Data()
            var eof = false
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 4096) { buffer, complete in
                eof = complete
                guard let buffer else { return 0 }
                bytes = Data(buffer)
                return buffer.count
            }
            do {
                guard !eof else { throw RemoteError.network }
                if bytes.isEmpty { return 1 }
                switch try greeting.consume(bytes) {
                case .authenticate:
                    framer.writeOutput(data: Data("AUTH TLS\r\n".utf8))
                case .encrypt:
                    guard let host = framer.options["host"] as? String else { throw RemoteError.invalidSettings }
                    try framer.prependApplicationProtocol(options: FTPTLSStream.options(host))
                    framer.passThroughInput()
                    framer.passThroughOutput()
                    framer.markReady()
                    return 0
                case nil: continue
                }
            } catch {
                framer.markFailed(error: .posix(.EPROTO))
                return 0
            }
        }
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message,
                      messageLength: Int, isComplete: Bool) {
        // No application output is permitted before the TLS layer is installed.
        framer.markFailed(error: .posix(.EPROTO))
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

// FTPJob runs blocking transports on a utility queue. Bridge one callback at
// a time and check cancellation even when no network callback arrives.
private final class FTPCompletion<Value: Sendable>: @unchecked Sendable {
    private let signal = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: Result<Value, RemoteError>?

    func complete(_ value: Result<Value, RemoteError>) {
        lock.withLock {
            guard result == nil else { return }
            result = value
            signal.signal()
        }
    }

    func wait(_ job: FTPJob, seconds: Int = 30) throws -> Value {
        let deadline = DispatchTime.now() + .seconds(seconds)
        while signal.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            try job.check()
            if DispatchTime.now() >= deadline { throw RemoteError.timeout }
        }
        guard let value = lock.withLock({ result }) else { throw RemoteError.network }
        return try value.get()
    }
}

final class FTPTLSStream: FTPProtectedStream {
    private let connection: NWConnection
    private let host: String
    private let job: FTPJob
    private let established = FTPCompletion<Void>()

    fileprivate static func options(_ host: String) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        return tls
    }

    init(host: String, port: UInt16, job: FTPJob, peer: NWEndpoint.Host? = nil) throws {
        try job.check()
        self.host = host
        self.job = job
        guard let port = NWEndpoint.Port(rawValue: port) else { throw RemoteError.invalidSettings }
        let parameters: NWParameters
        if peer == nil {
            parameters = .tcp
            let framer = NWProtocolFramer.Options(definition: .init(implementation: FTPUpgrade.self))
            framer["host"] = host
            parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        } else {
            parameters = NWParameters(tls: Self.options(host), tcp: .init())
        }
        connection = NWConnection(host: peer ?? .init(host), port: port, using: parameters)
        connection.stateUpdateHandler = { [established] state in
            switch state {
            case .ready: established.complete(.success(()))
            case .failed(.posix(.EPROTO)): established.complete(.failure(.unsupported))
            case .failed, .cancelled: established.complete(.failure(.network))
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "NSpace.FTPS", qos: .utility))
    }

    func ready() throws {
        try established.wait(job, seconds: 15)
        guard connection.metadata(definition: NWProtocolTLS.definition) != nil else {
            throw RemoteError.unsupported
        }
    }

    func passive(port: UInt16) throws -> any FTPProtectedStream {
        // EPSV advertises only a port. Use the actual control peer for data,
        // retaining the original server name for certificate verification.
        guard case let .hostPort(peer, _) = connection.currentPath?.remoteEndpoint else {
            throw RemoteError.unsupported
        }
        return try FTPTLSStream(host: host, port: port, job: job, peer: peer)
    }

    func send(_ bytes: Data) throws { try write(bytes) }
    func finish() throws { try write(nil) }

    private func write(_ content: Data?) throws {
        try job.check()
        let done = FTPCompletion<Void>()
        connection.send(content: content, contentContext: content == nil ? .finalMessage : .defaultMessage,
                        isComplete: true, completion: .contentProcessed { error in
            done.complete(error == nil ? .success(()) : .failure(.network))
        })
        try done.wait(job)
    }

    func receive() throws -> Data {
        try job.check()
        let done = FTPCompletion<Data>()
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
            if let data, !data.isEmpty, error == nil { done.complete(.success(data)) }
            else { done.complete(.failure(.network)) }
        }
        return try done.wait(job)
    }

    func cancel() { connection.cancel() }
}
