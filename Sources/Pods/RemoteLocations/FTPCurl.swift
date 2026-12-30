import Darwin
import Foundation

enum FTPRequest {
    case list(RemotePath)
    case download(RemotePath, FileHandle)
}

// Plain FTP exposes both credentials and contents. Use explicit FTPS (AUTH TLS)
// on the FTP port and require TLS on both channels, with system trust and name
// verification. Never downgrade on refusal. No proxy or user .curlrc settings.
struct FTPCurl: Sendable {
    let base: RemotePath
    private let origin: String
    private let settings: RemoteSettings
    private let caBundle: URL?

    // A private CA can be injected by a local test fixture. The provider
    // always uses system trust, and both modes verify the host and chain.
    init(settings: RemoteSettings, caBundle: URL? = nil) throws {
        let (host, base) = try settings.ftpAddress(for: .ftp)
        self.base = base
        guard !settings.username.contains(":"), settings.token.isEmpty,
              !settings.username.isEmpty || settings.password.isEmpty,
              settings.username.utf8.count + settings.password.utf8.count <= 2048 else {
            throw RemoteError.invalidSettings
        }
        let address = host.contains(":") ? "[\(host)]" : host
        origin = "ftp://\(address):\(settings.endpoint.port ?? 21)/"
        self.settings = settings
        self.caBundle = caBundle
    }

    // The only serialized credential is one quoted config line in a private
    // anonymous pipe. The contract rejects control characters (including CR/LF).
    private func configuration() -> Data {
        guard !settings.username.isEmpty else { return Data() }
        let credential = (settings.username + ":" + settings.password)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return Data("user = \"\(credential)\"\n".utf8)
    }

    func arguments(_ request: FTPRequest) throws -> [String] {
        var args = ["--disable", "--silent", "--globoff", "--proto", "=ftp",
                    "--ssl-reqd", "--tlsv1.2", "--ftp-skip-pasv-ip",
                    "--ftp-method", "singlecwd", "--path-as-is", "--connect-timeout", "15",
                    "--speed-time", "30", "--speed-limit", "1", "--config", "/dev/fd/2"]
        if let caBundle { args += ["--cacert", caBundle.path] }
        let path: RemotePath
        var directory = false
        switch request {
        case .list(let folder):
            args += ["--request", "MLSD"]
            path = folder
            directory = true
        case .download(let file, _):
            path = file
        }
        // A second slash after the authority is an absolute FTP path. Encode
        // components exactly once, including curl's ;type= and wildcard syntax.
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/")
        guard var escaped = path.path.addingPercentEncoding(withAllowedCharacters: safe) else {
            throw RemoteError.invalidPath
        }
        if directory && !escaped.hasSuffix("/") { escaped += "/" }
        args += ["--url", origin + escaped]
        return args
    }

    func execute(_ request: FTPRequest, _ job: FTPJob) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = try arguments(request)
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        // fd 2 is the read-only config pipe. No diagnostics or credentials in argv.
        let secret = Pipe()
        let writer = secret.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw RemoteError.localIO }
        process.standardError = secret.fileHandleForReading
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let listing = Pipe()
        switch request {
        case .list: process.standardOutput = listing
        case .download(_, let output): process.standardOutput = output
        }
        let (data, status) = try job.launch(process, timeout: 3600) { _ in
            try secret.fileHandleForReading.close()
            try writer.write(contentsOf: configuration())
            try writer.close()
            var result = Data()
            if case .list = request {
                while let bytes = try listing.fileHandleForReading.read(upToCount: 65_536), !bytes.isEmpty {
                    guard result.count + bytes.count <= 16 * 1024 * 1024 else {
                        throw RemoteError.invalidResponse
                    }
                    result.append(bytes)
                }
            }
            return result
        }
        switch status {
        case 0: return data
        case 1, 2, 4, 64: throw RemoteError.unsupported
        case 3: throw RemoteError.invalidSettings
        case 8, 13, 14, 18: throw RemoteError.invalidResponse
        case 9, 21, 25: throw RemoteError.permissionDenied
        case 19, 78: throw RemoteError.notFound
        case 23, 26: throw RemoteError.localIO
        case 28: throw RemoteError.timeout
        case 67: throw RemoteError.authentication
        default: throw RemoteError.network
        }
    }
}
