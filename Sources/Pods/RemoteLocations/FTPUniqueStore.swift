import Darwin
import Foundation

/// Only the production transport negotiates AUTH TLS. Both streams must finish
/// their own verified TLS handshake before accepting credentials or payload.
protocol FTPProtectedStream: AnyObject {
    func ready() throws
    func passive(port: UInt16) throws -> any FTPProtectedStream
    func send(_ bytes: Data) throws
    func receive() throws -> Data
    func finish() throws
    func cancel()
}

struct FTPReply {
    let code: Int
    let body: Data
    let multiline: Bool

    // A bounded RFC 959 reply, including any intermediate banner lines. Leave
    // following replies in the buffer, since 150 and 226 may share a read.
    static func take(from buffer: inout Data) throws -> Self? {
        guard buffer.count <= 65_536 else { throw RemoteError.invalidResponse }
        guard buffer.count >= 4 else { return nil }
        let digits = buffer.prefix(3)
        let separator = buffer[buffer.startIndex + 3]
        guard digits.allSatisfy({ (48...57).contains($0) }),
              let code = Int(String(decoding: digits, as: UTF8.self)),
              separator == 32 || separator == 45 else { throw RemoteError.invalidResponse }
        var start = buffer.startIndex
        while let lf = buffer[start...].firstIndex(of: 10) {
            guard lf > start, buffer[lf - 1] == 13 else { throw RemoteError.invalidResponse }
            let line = buffer[start..<(lf - 1)]
            if line.starts(with: digits), line.count >= 4, line[start + 3] == 32 {
                let reply = Self(code: code, body: Data(line.dropFirst(4)), multiline: separator == 45)
                buffer.removeSubrange(..<buffer.index(after: lf))
                return reply
            }
            start = buffer.index(after: lf)
        }
        return nil
    }
}

/// STOR and RNTO can replace existing files. curl's custom FTP request switch
/// doesn't provide an exclusive upload primitive. Use STOU on the protected
/// control channel itself and require the server's selected name before I/O.
struct FTPUniqueStore: Sendable {
    private let settings: RemoteSettings
    var connect: @Sendable (FTPJob) throws -> any FTPProtectedStream

    init(_ settings: RemoteSettings) throws {
        let host = try settings.ftpAddress(for: .ftp).host
        let port = UInt16(settings.endpoint.port ?? 21)
        self.settings = settings
        connect = { job in try FTPTLSStream(host: host, port: port, job: job) }
    }

    func upload(_ file: FileHandle, destination: RemotePath, job: FTPJob,
                accept: (String) -> Bool) throws -> String {
        var stat = Darwin.stat()
        guard fstat(file.fileDescriptor, &stat) == 0, stat.st_size >= 0 else { throw RemoteError.localIO }
        let control = try connect(job)
        defer { control.cancel() }
        try control.ready()
        var pending = Data()
        func receive() throws -> FTPReply {
            while true {
                if let reply = try FTPReply.take(from: &pending) { return reply }
                try job.check()
                let bytes = try control.receive()
                guard !bytes.isEmpty else { throw RemoteError.network }
                pending.append(bytes)
            }
        }
        func command(_ text: String) throws -> FTPReply {
            try job.check()
            guard pending.isEmpty, text.utf8.count <= 8_192,
                  !text.utf8.contains(where: { $0 == 13 || $0 == 10 || $0 == 0 }) else {
                throw RemoteError.invalidResponse
            }
            try control.send(Data((text + "\r\n").utf8))
            return try receive()
        }

        let anonymous = settings.username.isEmpty
        var login = try command("USER " + (anonymous ? "anonymous" : settings.username))
        if login.code == 331 {
            login = try command("PASS " + (anonymous ? "ftp@example.com" : settings.password))
        }
        guard login.code == 230 else { throw RemoteError.authentication }
        guard try command("PBSZ 0").code == 200, try command("PROT P").code == 200,
              try command("TYPE I").code == 200 else { throw RemoteError.unsupported }
        guard try command("CWD " + destination.parent.path).code == 250 else {
            throw RemoteError.permissionDenied
        }
        let port = try Self.passivePort(command("EPSV"))
        let data = try control.passive(port: port)
        defer { data.cancel() }
        try job.check()
        // Some servers wait for the transfer command before starting data TLS.
        // Start the passive connection above, then await both acknowledgements.
        let reply: FTPReply
        do { reply = try command("STOU " + destination.name) }
        catch { throw RemoteError.outcomeUnknown }
        if (400...599).contains(reply.code) { throw RemoteError.unsupported }
        do {
            let name = try Self.filename(reply, directory: destination.parent)
            guard accept(name), pending.isEmpty else { throw RemoteError.outcomeUnknown }
            try data.ready()
            var sent: Int64 = 0
            while true {
                try job.check()
                guard let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty else { break }
                sent += Int64(chunk.count)
                guard sent <= stat.st_size else { throw RemoteError.outcomeUnknown }
                try data.send(chunk)
            }
            guard sent == stat.st_size else { throw RemoteError.outcomeUnknown }
            try data.finish()
            let completed = try receive()
            guard completed.code == 226 || completed.code == 250 else { throw RemoteError.outcomeUnknown }
            return name
        } catch {
            // The server may already have published an empty or partial unique
            // file. There is no conditional DELE. Never remove by name alone.
            throw RemoteError.outcomeUnknown
        }
    }

    private static func passivePort(_ reply: FTPReply) throws -> UInt16 {
        guard reply.code == 229, let open = reply.body.firstIndex(of: 40),
              let close = reply.body[open...].firstIndex(of: 41) else { throw RemoteError.unsupported }
        let field = reply.body[(open + 1)..<close]
        guard field.count >= 5, let delimiter = field.first, (33...126).contains(delimiter),
              field.prefix(3).allSatisfy({ $0 == delimiter }), field.last == delimiter,
              field.dropFirst(3).dropLast().allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(String(decoding: field.dropFirst(3).dropLast(), as: UTF8.self)),
              port > 0 else { throw RemoteError.invalidResponse }
        return port
    }

    private static func filename(_ reply: FTPReply, directory: RemotePath) throws -> String {
        let marker = Data("FILE: ".utf8)
        guard (reply.code == 125 || reply.code == 150), !reply.multiline,
              reply.body.starts(with: marker) else { throw RemoteError.invalidResponse }
        var name = reply.body.dropFirst(marker.count)
        if name.first == 47 {
            let prefix = Data((directory.isRoot ? "/" : directory.path + "/").utf8)
            guard name.starts(with: prefix) else { throw RemoteError.invalidResponse }
            name = name.dropFirst(prefix.count)
        }
        guard let value = String(data: name, encoding: .utf8) else { throw RemoteError.invalidResponse }
        try RemotePath.validateComponent(value)
        return value
    }
}
