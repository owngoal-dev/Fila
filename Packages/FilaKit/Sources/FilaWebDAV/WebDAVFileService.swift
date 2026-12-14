import FilaBackendKit
import FilaLog
import Foundation

public final class WebDAVFileService: FileService, @unchecked Sendable {
    let transport: WebDAVTransport
    let rootName: String
    public let observation: RemoteDirectoryObservation

    init(transport: WebDAVTransport, rootName: String, observation: RemoteDirectoryObservation) {
        self.transport = transport
        self.rootName = rootName
        self.observation = observation
    }

    public convenience init?(
        profile: WebDAVProfile,
        password: String?,
        pollInterval: TimeInterval = RemoteDirectoryObservation.pollInterval,
        requestTimeout: TimeInterval = 30,
    ) {
        guard let baseURL = profile.baseURL else { return nil }
        self.init(
            transport: WebDAVTransport(baseURL: baseURL, username: profile.username, password: password, requestTimeout: requestTimeout),
            rootName: profile.displayName,
            observation: RemoteDirectoryObservation(interval: pollInterval),
        )
    }

    public func disconnect() async {
        transport.close()
        await MainActor.run { observation.finishAll(throwing: WebDAVError.disconnected) }
    }

    @MainActor
    public func invalidate(_ directories: [ServicePath]) { observation.invalidate(directories.map(\.description)) }

    public func list(_ directory: ServicePath) async throws -> FileListing {
        FileListing { [self] in
            let delivered = Delivered()
            return FileListing.Source(
                next: { guard delivered.take() else { return nil }; return try await self.members(of: directory).children },
                close: {},
            )
        }
    }

    public func details(_ path: ServicePath) async throws -> FileEntry {
        guard let resource = try await propfind(path, depth: "0", collection: false).first else {
            throw WebDAVError.invalidResponse
        }
        return entry(for: resource, name: path.name ?? rootName)
    }

    public func copyContents(of path: ServicePath, to descriptor: Int32, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        var request = URLRequest(url: transport.url(for: path.components, collection: false))
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        progress(TransferProgress(completed: 0, expected: nil))
        let reply = try await send(request, path: path, sink: .descriptor(descriptor) { written, expected in
            progress(TransferProgress(completed: written, expected: expected))
        })
        guard reply.status == 200 else { throw Self.refusal(reply, path: path) }
    }

    public func changes(in directory: ServicePath) async throws -> AsyncThrowingStream<Void, Error> {
        await observation.subscribe(directory.description) { [self] in
            let resource = try await propfind(directory, depth: "0", collection: true).first
            return "\(resource?.etag ?? "")|\(resource?.lastModified?.timeIntervalSince1970 ?? 0)"
        }
    }

    func members(of directory: ServicePath) async throws -> (own: WebDAVResource?, children: [FileEntry], others: Int) {
        let resources = try await propfind(directory, depth: "1", collection: true)
        let requestURL = transport.url(for: directory.components, collection: true)
        let requested = (URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?.percentEncodedPath)
            .flatMap(WebDAVResource.components(ofEncodedPath:)) ?? []
        let split = Self.split(resources, requested: requested)
        var children: [FileEntry] = []
        for (resource, name) in split.children {
            guard (try? directory.appending(name)) != nil else {
                FilaLog.warning("webdav: skipped an entry the server named \(name.debugDescription)")
                continue
            }
            children.append(entry(for: resource, name: name))
        }
        if split.skipped > 0 { FilaLog.warning("webdav: skipped \(split.skipped) entries outside \(directory)") }
        return (split.own, children, resources.count - (split.own == nil ? 0 : 1))
    }

    static func split(
        _ resources: [WebDAVResource],
        requested: [String],
    ) -> (own: WebDAVResource?, children: [(WebDAVResource, String)], skipped: Int) {
        let parsed = resources.compactMap { resource in
            resource.components.map { (resource: resource, key: $0.map(\.precomposedStringWithCanonicalMapping), names: $0) }
        }
        let requestedKey = requested.map(\.precomposedStringWithCanonicalMapping)
        var ownKey = parsed.first { $0.key == requestedKey }?.key
        if ownKey == nil, let shortest = parsed.min(by: { $0.key.count < $1.key.count }) {
            if parsed.count == 1 {
                if shortest.key.last == requestedKey.last { ownKey = shortest.key }
            } else if parsed.allSatisfy({ $0.key == shortest.key || ($0.key.count > shortest.key.count
                    && Array($0.key.prefix(shortest.key.count)) == shortest.key) }),
                parsed.filter({ $0.key == shortest.key }).count == 1
            {
                ownKey = shortest.key
            }
        }
        let base = ownKey ?? requestedKey
        var own: WebDAVResource?, children: [(WebDAVResource, String)] = [], skipped = 0
        for item in parsed {
            if item.key == base {
                own = item.resource
            } else if item.key.count == base.count + 1, Array(item.key.prefix(base.count)) == base, let name = item.names.last {
                children.append((item.resource, name))
            } else {
                skipped += 1
            }
        }
        return (own, children, skipped)
    }

    func entry(for resource: WebDAVResource, name: String) -> FileEntry {
        FileEntry(
            name: name,
            kind: resource.isCollection ? .directory : .file,
            size: resource.isCollection ? nil : resource.contentLength,
            modified: resource.lastModified,
            isHidden: name.hasPrefix("."),
        )
    }

    func propfind(_ path: ServicePath, depth: String, collection: Bool) async throws -> [WebDAVResource] {
        var request = URLRequest(url: transport.url(for: path.components, collection: collection || path.isRoot))
        request.httpMethod = "PROPFIND"
        request.setValue(depth, forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = WebDAVMultistatus.propfindBody
        let reply = try await send(request, path: path)
        switch reply.status {
        case 300 ..< 400 where !collection && !path.isRoot:
            return try await propfind(path, depth: depth, collection: true)
        case 207:
            return try WebDAVMultistatus.parse(reply.body)
        case 200 ..< 300, 405, 501:
            throw WebDAVError.notWebDAV
        default:
            throw Self.refusal(reply, path: path)
        }
    }

    func send(
        _ request: URLRequest, path _: ServicePath, upload: WebDAVTransport.Upload? = nil, sink: WebDAVTransport.Sink = .collect,
    ) async throws -> WebDAVTransport.Reply {
        do { return try await transport.send(request, upload: upload, sink: sink) }
        catch is CancellationError { throw CancellationError() }
        catch { throw WebDAVError.map(error) }
    }

    static func refusal(_ reply: WebDAVTransport.Reply, path: ServicePath) -> WebDAVError {
        let shown = path.description
        switch reply.status {
        case 401: return .authenticationFailed
        case 403: return .accessDenied(path: shown)
        case 404, 410: return .notFound(path: shown)
        case 412: return .changedOnServer(path: shown)
        case 507: return .insufficientStorage
        case 300 ..< 400: return .notWebDAV
        default: return .server(status: reply.status, path: shown)
        }
    }

    private final class Delivered: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func take() -> Bool {
            lock.lock(); defer { lock.unlock(); done = true }
            return !done
        }
    }
}
