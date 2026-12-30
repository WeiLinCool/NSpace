import Foundation

// SFTP v3 frames over the OpenSSH subsystem. Names are length-prefixed bytes,
// never command lines, glob patterns, shell words or parsed "ls" output.
struct SFTPPacket {
    var data = Data()
    private var offset = 0

    init(_ data: Data = Data()) { self.data = data }

    mutating func uint(_ n: UInt32) {
        withUnsafeBytes(of: n.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func uint64(_ n: UInt64) {
        withUnsafeBytes(of: n.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func bytes(_ value: Data) {
        uint(UInt32(value.count))
        data.append(value)
    }

    mutating func string(_ value: String) { bytes(Data(value.utf8)) }

    mutating func read<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard data.count - offset >= size else { throw RemoteError.invalidResponse }
        defer { offset += size }
        return data.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    mutating func readBytes() throws -> Data {
        let size = Int(try read(UInt32.self))
        guard size <= data.count - offset else { throw RemoteError.invalidResponse }
        defer { offset += size }
        return data.subdata(in: offset..<(offset + size))
    }

    mutating func name() throws -> String {
        guard let value = String(data: try readBytes(), encoding: .utf8) else {
            throw RemoteError.invalidResponse
        }
        return value
    }

    mutating func attributes() throws -> SFTPAttributes {
        let fields = try read(UInt32.self)
        guard fields & ~0x8000_000F == 0 else { throw RemoteError.invalidResponse }
        var attributes = SFTPAttributes()
        if fields & 1 != 0 {
            let size = try read(UInt64.self)
            guard size <= Int64.max else { throw RemoteError.invalidResponse }
            attributes.size = Int64(size)
        }
        if fields & 2 != 0 { _ = try read(UInt64.self) } // uid + gid
        if fields & 4 != 0 { attributes.type = try read(UInt32.self) & 0o170000 }
        if fields & 8 != 0 {
            _ = try read(UInt32.self)
            attributes.modified = Date(timeIntervalSince1970: Double(try read(UInt32.self)))
        }
        if fields & 0x8000_0000 != 0 {
            let count = try read(UInt32.self)
            guard count <= 256 else { throw RemoteError.invalidResponse }
            for _ in 0..<count { _ = try readBytes(); _ = try readBytes() }
        }
        return attributes
    }
}

struct SFTPAttributes {
    var size: Int64?
    var modified: Date?
    var type: UInt32?
    var directory: Bool { type == 0o040000 }
    var regular: Bool { type == 0o100000 }
}

final class SFTPChannel {
    // One outstanding request, checked by id. Cap untrusted frame lengths
    // before allocating memory, including during the initial handshake.
    private let input: FileHandle
    private let output: FileHandle
    private let timer: DispatchSourceTimer
    private let job: FTPJob
    private var sequence: UInt32 = 0

    init(input: FileHandle, output: FileHandle, timer: DispatchSourceTimer, job: FTPJob) throws {
        self.input = input
        self.output = output
        self.timer = timer
        self.job = job
        var version = try exchange(Data([1, 0, 0, 0, 3])) // INIT v3
        guard try version.read(UInt8.self) == 2, try version.read(UInt32.self) == 3 else {
            throw RemoteError.unsupported
        }
    }

    private func receive(_ length: Int) throws -> Data {
        var data = Data()
        while data.count < length {
            guard let more = try output.read(upToCount: length - data.count), !more.isEmpty else {
                throw RemoteError.network
            }
            data.append(more)
        }
        return data
    }

    private func exchange(_ body: Data) throws -> SFTPPacket {
        try job.check()
        timer.schedule(deadline: .now() + 40)
        var frame = SFTPPacket()
        frame.bytes(body)
        do { try input.write(contentsOf: frame.data) } catch { throw RemoteError.network }
        var header = SFTPPacket(try receive(4))
        let size = Int(try header.read(UInt32.self))
        guard (5...1_048_576).contains(size) else { throw RemoteError.invalidResponse }
        return SFTPPacket(try receive(size))
    }

    enum Operation: UInt8 {
        case open = 3, close, read, write, lstat, fstat
        case opendir = 11, readdir, remove
        case rename = 18
    }

    enum Reply: UInt8 { case status = 101, handle, data, name, attributes }

    func request(_ operation: Operation, _ expected: Reply = .status,
                 _ encode: (inout SFTPPacket) -> Void) throws -> SFTPPacket? {
        sequence &+= 1
        var request = SFTPPacket(Data([operation.rawValue]))
        request.uint(sequence)
        encode(&request)
        var response = try exchange(request.data)
        let code = try response.read(UInt8.self)
        guard try response.read(UInt32.self) == sequence else { throw RemoteError.invalidResponse }
        if code == Reply.status.rawValue {
            switch try response.read(UInt32.self) {
            case 0 where expected == .status: return response
            case 1 where operation == .read || operation == .readdir: return nil
            case 2: throw RemoteError.notFound
            case 3, 4: throw RemoteError.permissionDenied
            case 6, 7: throw RemoteError.network
            case 8: throw RemoteError.unsupported
            default: throw RemoteError.invalidResponse
            }
        }
        guard code == expected.rawValue else { throw RemoteError.invalidResponse }
        return response
    }

    func command(_ operation: Operation, _ encode: (inout SFTPPacket) -> Void) throws {
        _ = try request(operation, .status, encode)
    }

    func handle(_ operation: Operation, _ encode: (inout SFTPPacket) -> Void) throws -> Data {
        guard var reply = try request(operation, .handle, encode) else { throw RemoteError.invalidResponse }
        let value = try reply.readBytes()
        guard value.count <= 256 else { throw RemoteError.invalidResponse }
        return value
    }

    func attributes(_ operation: Operation, _ value: Data) throws -> SFTPAttributes {
        guard var reply = try request(operation, .attributes, { $0.bytes(value) }) else {
            throw RemoteError.invalidResponse
        }
        return try reply.attributes()
    }
}
