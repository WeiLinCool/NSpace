import Foundation
import Synchronization

/// One serial task delegate for each S3 or WebDAV request. Only didCompleteWithError
/// releases the caller, so cancellation cannot race file close or publication.
final class RemoteHTTPResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Service { case s3, webDAV }
    private static let putSuccessCodes = [200, 201, 204]

    private let service: Service
    private let completion: CheckedContinuation<Data, any Error>
    private let output: FileHandle?
    private var response: HTTPURLResponse?
    private var failure: RemoteError?
    private var s3ErrorStatus: Int?
    private var body = Data()
    private var limit = 64 * 1024
    private var expected: Int64 = -1
    private var received: Int64 = 0

    private init(service: Service, completion: CheckedContinuation<Data, any Error>, output: FileHandle?) {
        self.service = service
        self.completion = completion
        self.output = output
    }

    /// Stream straight into the caller's exclusive RemoteLocalFiles staging area.
    /// URLSession download tasks may leave resumable data behind on cancellation.
    static func download(_ request: URLRequest, in session: URLSession, service: Service, to temporary: URL) async throws {
        let output = try CloudDriveIO.output(temporary.path)
        do { _ = try await run(request, in: session, service: service, output: output) }
        catch {
            try? output.close()
            throw error
        }
        do { try output.close() } catch { throw RemoteError.localIO }
    }

    static func run(_ request: URLRequest, in session: URLSession, service: Service,
                    output: FileHandle? = nil, upload: URL? = nil) async throws -> Data {
        try Task.checkCancellation()
        let current = Mutex<URLSessionTask?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { completion in
                // Make the final cancellation check and dispatch atomic with respect to onCancel.
                let dispatched = current.withLock { current in
                    guard !Task.isCancelled else { return false }
                    let task = upload.map { session.uploadTask(with: request, fromFile: $0) }
                        ?? session.dataTask(with: request)
                    task.delegate = RemoteHTTPResponse(service: service, completion: completion, output: output)
                    current = task
                    task.resume()
                    return true
                }
                if !dispatched { completion.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            current.withLock { $0 }?.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        failure = service == .s3 ? .invalidSettings : .invalidResponse
        completionHandler(nil)
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            // Explicit Authorization header only. Never consult stored credentials or retry.
            failure = .authentication
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.url == dataTask.originalRequest?.url,
              failure == nil, self.response == nil else {
            failure = failure ?? .invalidResponse
            return completionHandler(.cancel)
        }
        self.response = http
        let code = http.statusCode
        if !(200...299).contains(code) {
            guard service == .s3 else {
                failure = WebDAVResponse.error(code)
                return completionHandler(.cancel)
            }
            // S3 refines HTTP errors using a bounded XML body. Never write it to the destination.
            s3ErrorStatus = code
            return completionHandler(.allow)
        }
        switch (service, dataTask.originalRequest?.httpMethod) {
        case (.webDAV, "PROPFIND") where code == 207: limit = WebDAVListing.byteLimit
        case (.s3, "GET") where code == 200: limit = 8 * 1024 * 1024
        case (.webDAV, "GET") where code == 200: break
        case (_, "PUT") where Self.putSuccessCodes.contains(code):
            if service == .webDAV { limit = WebDAVListing.byteLimit }
        default: failure = .invalidResponse
        }
        if http.value(forHTTPHeaderField: "Content-Range") != nil { failure = .invalidResponse }
        guard let length = contentLength(http) else {
            failure = .invalidResponse
            return completionHandler(.cancel)
        }
        expected = length
        if code == 204 {
            if expected > 0 { failure = .invalidResponse }
            expected = 0
        }
        if output == nil, expected > limit { failure = .invalidResponse }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    // A missing length permits streaming until EOF. A malformed explicit length does not.
    private func contentLength(_ http: HTTPURLResponse) -> Int64? {
        let raw = http.value(forHTTPHeaderField: "Content-Length")?.trimmingCharacters(in: .whitespaces)
        let length: Int64
        if let raw {
            guard raw.utf8.allSatisfy({ (48...57).contains($0) }), let bytes = Int64(raw) else { return nil }
            length = bytes
        } else {
            length = http.expectedContentLength
        }
        // WebDAV may return a compressed representation that URLSession has already decoded.
        let encodings = http.value(forHTTPHeaderField: "Content-Encoding")?.split(separator: ",") ?? []
        if service == .webDAV, encodings.contains(where: {
            $0.trimmingCharacters(in: .whitespaces).lowercased() != "identity"
        }) { return -1 }
        return length
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard response != nil, failure == nil else { return }
        received += Int64(data.count)
        if expected >= 0 && received > expected {
            failure = .invalidResponse
        } else if let output, s3ErrorStatus == nil {
            do { try output.write(contentsOf: data) }
            catch { failure = .localIO }
        } else if received > limit {
            failure = s3ErrorStatus.map { S3Failure.response($0, body: Data()) } ?? .invalidResponse
        } else {
            body.append(data)
        }
        if failure != nil { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let isPut = task.originalRequest?.httpMethod == "PUT"
        let incomplete = expected >= 0 && expected != received
        // A create acknowledgement can precede a failure while reading the response.
        // The peer may already have committed, but an unfinished body could contain an error.
        if isPut {
            if let response, Self.putSuccessCodes.contains(response.statusCode),
               failure != nil || error != nil || incomplete {
                return completion.resume(throwing: RemoteError.outcomeUnknown)
            }
            // URLSession may buffer both the headers and a short body while determining
            // its MIME type. Without a definitive reply, interruption of a dispatched PUT
            // is not evidence that the server did not create the object.
            if response == nil, failure == nil, let code = (error as? URLError)?.code,
               [.cancelled, .timedOut, .networkConnectionLost, .cannotParseResponse,
                .cannotDecodeRawData, .cannotDecodeContentData].contains(code) {
                return completion.resume(throwing: RemoteError.outcomeUnknown)
            }
        }
        if let failure { return completion.resume(throwing: failure) }
        if let error {
            switch (error as? URLError)?.code {
            case .cancelled: return completion.resume(throwing: CancellationError())
            case .timedOut: return completion.resume(throwing: RemoteError.timeout)
            case .userAuthenticationRequired, .userCancelledAuthentication:
                return completion.resume(throwing: RemoteError.authentication)
            default: return completion.resume(throwing: RemoteError.network)
            }
        }
        if let s3ErrorStatus { return completion.resume(throwing: S3Failure.response(s3ErrorStatus, body: body)) }
        guard let response, !incomplete else {
            return completion.resume(throwing: RemoteError.invalidResponse)
        }
        if isPut, !body.isEmpty {
            switch service {
            case .s3:
                // PutObject has no success document. A proxy may return an S3 Error under HTTP 200.
                if !body.allSatisfy({ [9, 10, 13, 32].contains($0) }) {
                    return completion.resume(throwing: S3Failure.response(response.statusCode, body: body))
                }
            case .webDAV:
                do { try WebDAVResponse.validatePut(body, mimeType: response.mimeType) }
                catch { return completion.resume(throwing: error) }
            }
        }
        completion.resume(returning: body)
    }
}
