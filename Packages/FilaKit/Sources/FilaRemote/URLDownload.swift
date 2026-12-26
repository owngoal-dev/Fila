import FilaFileOps
import FilaProtocol
import Foundation

public enum URLDownload {
    public struct Progress: Sendable {
        public let received: Int64
        public let total: Int64
        public let name: String
    }

    public enum Failure: Error, Equatable {
        case unsupportedScheme
        case httpStatus(Int)
        case noBody
        case networkDenied
    }

    /// The one web address `text` holds, or nil when there is none or more than one.
    public static func link(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains(where: \.isWhitespace), let whole = URL(string: trimmed), isWebAddress(whole) { return whole }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let found = detector.matches(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)).compactMap(\.url).filter(isWebAddress)
        return found.count == 1 ? found[0] : nil
    }

    private static func isWebAddress(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host?.isEmpty == false
    }

    public static func fetch(
        _ url: URL,
        into directory: URL,
        progress: @escaping @Sendable (Progress) -> Void,
    ) async throws -> URL {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw Failure.unsupportedScheme
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try StorageSpace.requireAvailable(at: FileManager.default.temporaryDirectory.path)
        try StorageSpace.requireAvailable(at: directory.path)

        _ = NetworkReachability.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = true
        let observer = DownloadObserver(directory: directory, fallbackName: suggestedName(for: url), report: progress)
        let session = URLSession(configuration: configuration, delegate: observer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                observer.attach(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    public static func suggestedName(for url: URL) -> String { sanitize(url.lastPathComponent) ?? "download" }

    static func sanitize(_ name: String) -> String? {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.contains(where: { $0 != "_" && $0 != "." }) else { return nil }
        return cleaned
    }
}

private final class DownloadObserver: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private static let reportInterval: Int64 = 256 * 1024
    /// Long enough to answer the system's network permission prompt, which the first request brings up.
    private static let connectivityGrace: UInt64 = 20
    private static let responseGrace: UInt64 = 60

    private let directory: URL
    private let fallbackName: String
    private let report: @Sendable (URLDownload.Progress) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var outcome: Result<URL, Error>?
    private var isSettled = false
    private var reported: Int64 = -1

    init(directory: URL, fallbackName: String, report: @escaping @Sendable (URLDownload.Progress) -> Void) {
        self.directory = directory
        self.fallbackName = fallbackName
        self.report = report
    }

    func attach(_ continuation: CheckedContinuation<URL, Error>) {
        lock.lock()
        if let outcome {
            self.outcome = nil
            lock.unlock()
            continuation.resume(with: outcome)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    private func settle(_ result: Result<URL, Error>) {
        lock.lock()
        guard !isSettled else { lock.unlock(); return }
        isSettled = true
        let waiting = continuation
        continuation = nil
        if waiting == nil { outcome = result }
        lock.unlock()
        waiting?.resume(with: result)
    }

    func urlSession(_: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        Task { [self] in
            guard let failure = await connectivityFailure(of: task) else { return }
            settle(.failure(failure))
            task.cancel()
        }
    }

    private func connectivityFailure(of task: URLSessionTask) async -> Error? {
        let reachability = NetworkReachability.shared
        guard reachability.isOffline else { return URLError(.cannotConnectToHost) }
        for _ in 0 ..< Self.connectivityGrace where reachability.isOffline && task.state == .running {
            try? await Task.sleep(nanoseconds: NSEC_PER_SEC)
        }
        if reachability.isOffline {
            return reachability.isDenied ? URLDownload.Failure.networkDenied : URLError(.notConnectedToInternet)
        }
        try? await Task.sleep(nanoseconds: Self.responseGrace * NSEC_PER_SEC)
        return task.state == .running && task.response == nil ? URLError(.timedOut) : nil
    }

    func urlSession(
        _: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64,
    ) {
        do {
            try StorageSpace.requireAvailable(at: FileManager.default.temporaryDirectory.path)
        } catch {
            settle(.failure(error))
            downloadTask.cancel()
            return
        }
        guard totalBytesWritten == totalBytesExpectedToWrite || totalBytesWritten - reported >= Self.reportInterval else { return }
        reported = totalBytesWritten
        report(URLDownload.Progress(received: totalBytesWritten, total: totalBytesExpectedToWrite, name: fallbackName))
    }

    func urlSession(_: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let response = downloadTask.response as? HTTPURLResponse, !(200 ... 299).contains(response.statusCode) {
            settle(.failure(URLDownload.Failure.httpStatus(response.statusCode)))
            return
        }
        let name = downloadTask.response?.suggestedFilename.flatMap(URLDownload.sanitize) ?? fallbackName
        let target = directory.appendingPathComponent(name)
        do {
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
            settle(.success(target))
        } catch {
            settle(.failure(error))
        }
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { settle(.failure(URLDownload.Failure.noBody)); return }
        settle(.failure((error as? URLError)?.code == .cancelled ? CancellationError() : error))
    }
}
