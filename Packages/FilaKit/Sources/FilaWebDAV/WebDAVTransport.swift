import Darwin
import FilaLog
import Foundation

final class WebDAVTransport: NSObject, @unchecked Sendable {
    static let collectLimit = 32 << 20
    static let uploadChunk = 256 << 10
    private static let pathCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    let baseURL: URL
    private let username: String?
    private let password: String?
    private let lock = NSLock()
    private var session: URLSession?
    private var exchanges: [Int: Exchange] = [:]

    enum Sink {
        case collect
        case descriptor(Int32, progress: @Sendable (_ written: Int64, _ expected: Int64?) -> Void)
    }

    struct Upload: Sendable {
        let descriptor: Int32
        let size: Int64
        let progress: @Sendable (Int64) -> Void
    }

    struct Reply: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data

        var isSuccess: Bool { (200 ..< 300).contains(status) }

        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    init(baseURL: URL, username: String?, password: String?, requestTimeout: TimeInterval = 30) {
        self.baseURL = baseURL
        self.username = username
        self.password = password
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 4
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "wiki.qaq.fila.webdav"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func close() {
        lock.lock()
        let session = session
        self.session = nil
        lock.unlock()
        session?.invalidateAndCancel()
    }

    func send(_ request: URLRequest, upload: Upload? = nil, sink: Sink = .collect) async throws -> Reply {
        let exchange = Exchange(sink: sink, upload: upload)
        let task = try makeTask(request, upload: upload, exchange: exchange)
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    exchange.start(continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            throw Task.isCancelled ? CancellationError() : error
        }
    }

    private func makeTask(_ request: URLRequest, upload: Upload?, exchange: Exchange) throws -> URLSessionTask {
        lock.lock(); defer { lock.unlock() }
        guard let session else { throw WebDAVError.disconnected }
        let task: URLSessionTask
        if let upload {
            var streamed = request
            streamed.setValue(String(upload.size), forHTTPHeaderField: "Content-Length")
            task = session.uploadTask(withStreamedRequest: streamed)
        } else {
            task = session.dataTask(with: request)
        }
        exchanges[task.taskIdentifier] = exchange
        exchange.task = task
        return task
    }

    func url(for components: [String], collection: Bool) -> URL {
        var url = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        var path = url.percentEncodedPath
        for component in components {
            path += (component.addingPercentEncoding(withAllowedCharacters: Self.pathCharacters) ?? component) + "/"
        }
        if !collection, !components.isEmpty { path.removeLast() }
        url.percentEncodedPath = path
        return url.url!
    }

    private func exchange(for task: URLSessionTask) -> Exchange? {
        lock.lock(); defer { lock.unlock() }; return exchanges[task.taskIdentifier]
    }

    private func finish(_ task: URLSessionTask) -> Exchange? {
        lock.lock(); defer { lock.unlock() }; return exchanges.removeValue(forKey: task.taskIdentifier)
    }

    private func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme?.lowercased() == b.scheme?.lowercased()
            && a.host?.lowercased() == b.host?.lowercased()
            && (a.port ?? (a.scheme == "https" ? 443 : 80)) == (b.port ?? (b.scheme == "https" ? 443 : 80))
    }
}

extension WebDAVTransport: URLSessionDataDelegate {
    func urlSession(
        _: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void,
    ) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodDefault:
            guard let username, challenge.previousFailureCount == 0,
                  let original = task.originalRequest?.url, sameOrigin(original, baseURL)
            else { completionHandler(.performDefaultHandling, nil); return }
            completionHandler(.useCredential, URLCredential(user: username, password: password ?? "", persistence: .forSession))
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void,
    ) {
        let method = task.originalRequest?.httpMethod ?? "GET"
        guard method == "GET" || method == "HEAD", let url = request.url, sameOrigin(url, baseURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        completionHandler(exchange(for: task)?.makeBodyStream())
    }

    func urlSession(_: URLSession, task: URLSessionTask, didSendBodyData _: Int64, totalBytesSent: Int64, totalBytesExpectedToSend _: Int64) {
        exchange(for: task)?.upload?.progress(totalBytesSent)
    }

    func urlSession(
        _: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void,
    ) {
        exchange(for: dataTask)?.expect(response.expectedContentLength)
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let exchange = exchange(for: dataTask) else { return }
        let status = (dataTask.response as? HTTPURLResponse)?.statusCode ?? 0
        if !exchange.receive(data, status: status) { dataTask.cancel() }
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(task)?.complete(response: task.response as? HTTPURLResponse, error: error)
    }
}

private final class Exchange: @unchecked Sendable {
    let sink: WebDAVTransport.Sink
    let upload: WebDAVTransport.Upload?
    weak var task: URLSessionTask?

    private let lock = NSLock()
    private var continuation: CheckedContinuation<WebDAVTransport.Reply, Error>?
    private var outcome: Result<WebDAVTransport.Reply, Error>?
    private var collected = Data()
    private var written: Int64 = 0
    private var failure: WebDAVError?
    private var writer: BodyWriter?
    private var expectedLength: Int64?

    init(sink: WebDAVTransport.Sink, upload: WebDAVTransport.Upload?) {
        self.sink = sink
        self.upload = upload
    }

    func start(_ continuation: CheckedContinuation<WebDAVTransport.Reply, Error>) {
        lock.lock()
        guard let outcome else {
            self.continuation = continuation
            lock.unlock()
            return
        }
        lock.unlock()
        continuation.resume(with: outcome)
    }

    func makeBodyStream() -> InputStream? {
        guard let upload else { return nil }
        lock.lock()
        writer?.stop()
        let next = BodyWriter(upload: upload) { [weak self] error in self?.fail(error) }
        writer = next
        lock.unlock()
        return next.start()
    }

    func expect(_ length: Int64) {
        lock.lock()
        expectedLength = length >= 0 ? length : nil
        lock.unlock()
    }

    func receive(_ data: Data, status: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard failure == nil else { return false }
        if case let .descriptor(descriptor, progress) = sink, (200 ..< 300).contains(status) {
            do { try Self.write(data, to: descriptor) }
            catch let error as WebDAVError { failure = error; return false }
            catch { failure = .descriptorWrite(code: EIO); return false }
            written += Int64(data.count)
            progress(written, expectedLength)
            return true
        }
        guard collected.count + data.count <= WebDAVTransport.collectLimit else {
            failure = .invalidResponse
            return false
        }
        collected.append(data)
        return true
    }

    private func fail(_ error: WebDAVError) {
        lock.lock()
        if failure == nil { failure = error }
        let task = task
        lock.unlock()
        task?.cancel()
    }

    func complete(response: HTTPURLResponse?, error: Error?) {
        let result: Result<WebDAVTransport.Reply, Error>
        lock.lock()
        writer?.stop()
        writer = nil
        if let failure {
            result = .failure(failure)
        } else if let error {
            result = .failure(error)
        } else if let response {
            var headers: [String: String] = [:]
            for (key, value) in response.allHeaderFields {
                if let key = key as? String, let value = value as? String { headers[key] = value }
            }
            result = .success(.init(status: response.statusCode, headers: headers, body: collected))
        } else {
            result = .failure(WebDAVError.invalidResponse)
        }
        let continuation = continuation
        self.continuation = nil
        if continuation == nil { outcome = result }
        lock.unlock()
        continuation?.resume(with: result)
    }

    static func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let result = Darwin.write(descriptor, base + offset, buffer.count - offset)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw WebDAVError.descriptorWrite(code: errno)
                }
                offset += result
            }
        }
    }
}

private final class BodyWriter: @unchecked Sendable {
    private let upload: WebDAVTransport.Upload
    private let onFailure: (WebDAVError) -> Void
    private let lock = NSLock()
    private var stopped = false

    init(upload: WebDAVTransport.Upload, onFailure: @escaping (WebDAVError) -> Void) {
        self.upload = upload
        self.onFailure = onFailure
    }

    func start() -> InputStream? {
        var input: InputStream?, output: OutputStream?
        Stream.getBoundStreams(withBufferSize: WebDAVTransport.uploadChunk, inputStream: &input, outputStream: &output)
        guard let input, let output else { return nil }
        let thread = Thread { [self] in run(output) }
        thread.name = "wiki.qaq.fila.webdav-upload"
        thread.start()
        return input
    }

    func stop() { lock.lock(); stopped = true; lock.unlock() }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func run(_ output: OutputStream) {
        output.open()
        defer { output.close() }
        var buffer = [UInt8](repeating: 0, count: WebDAVTransport.uploadChunk)
        var offset: Int64 = 0
        while offset < upload.size, !isStopped {
            let wanted = Int(min(Int64(buffer.count), upload.size - offset))
            let got = buffer.withUnsafeMutableBytes { pread(upload.descriptor, $0.baseAddress, wanted, off_t(offset)) }
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { onFailure(.descriptorRead(code: got < 0 ? errno : EIO)); return }
            var sent = 0
            while sent < got {
                if isStopped { return }
                let result = buffer.withUnsafeBytes { output.write($0.baseAddress!.assumingMemoryBound(to: UInt8.self) + sent, maxLength: got - sent) }
                guard result > 0 else { return }
                sent += result
            }
            offset += Int64(got)
        }
    }
}
