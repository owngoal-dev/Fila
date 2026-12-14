import FilaBackendKit
import FilaLog
import Foundation

extension WebDAVFileService: WritableFileService {
    public func createDirectory(_ directory: ServicePath) async throws {
        var request = URLRequest(url: transport.url(for: directory.components, collection: true))
        request.httpMethod = "MKCOL"
        let reply = try await send(request, path: directory)
        switch reply.status {
        case 200 ..< 300: return
        case 405: throw WriteFailure.alreadyExists(directory)
        case 409: throw WriteFailure.notFound(directory)
        default: throw Self.classify(Self.refusal(reply, path: directory), at: directory)
        }
    }

    public func writeFile(
        from descriptor: Int32, size: Int64, to destination: ServicePath, policy: PublishPolicy,
        progress: @escaping @Sendable (TransferProgress) -> Void,
    ) async throws {
        guard let parent = destination.parent else { throw WriteFailure.alreadyExists(destination) }
        let temporary = try parent.appending(".fila-transfer-" + UUID().uuidString)
        try await checkDestination(destination, policy: policy)

        progress(TransferProgress(completed: 0, expected: size))
        var request = URLRequest(url: transport.url(for: temporary.components, collection: false))
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let upload = WebDAVTransport.Upload(descriptor: descriptor, size: size) { sent in
            progress(TransferProgress(completed: sent, expected: size))
        }
        let reply: WebDAVTransport.Reply
        do {
            reply = try await transport.send(request, upload: upload)
        } catch {
            await discard(temporary, interrupted: error is CancellationError || WebDAVError.mayHaveBeenSent(error))
            throw error is CancellationError ? error : WebDAVError.map(error)
        }
        guard reply.isSuccess else {
            await discard(temporary)
            if reply.status == 409 { throw WriteFailure.notFound(destination) }
            throw Self.classify(Self.refusal(reply, path: destination), at: destination)
        }
        progress(TransferProgress(completed: size, expected: size))

        do {
            try Task.checkCancellation()
            if policy == .replace { try await refuseFolder(at: destination) }
            try await publish(temporary, to: destination, replace: policy == .replace)
        } catch let failure as WriteFailure {
            if case .publicationUnknown = failure { throw failure }
            await discard(temporary)
            throw failure
        } catch {
            await discard(temporary)
            throw error
        }
    }

    public func removeFile(_ path: ServicePath) async throws {
        let resource: WebDAVResource?
        do { resource = try await propfind(path, depth: "0", collection: false).first }
        catch let error as WebDAVError { throw Self.classify(error, at: path) }
        guard let resource, !resource.isCollection else { throw WebDAVError.wrongKind(path: path.description) }
        try await delete(path, collection: false, etag: resource.etag)
    }

    public func removeEmptyDirectory(_ path: ServicePath) async throws {
        let members: (own: WebDAVResource?, children: [FileEntry], others: Int)
        do { members = try await self.members(of: path) }
        catch let error as WebDAVError { throw Self.classify(error, at: path) }
        guard let own = members.own, own.isCollection else { throw WebDAVError.wrongKind(path: path.description) }
        guard members.others == 0 else { throw WriteFailure.notEmpty(path) }
        try await delete(path, collection: true, etag: own.etag)
    }

    public func move(_ source: ServicePath, to destination: ServicePath, policy: PublishPolicy) async throws {
        let sourceKind: FileEntry.Kind
        do { sourceKind = try await details(source).kind }
        catch WebDAVError.notFound { throw WriteFailure.notFound(source) }
        if policy == .replace { try await refuseFolder(at: destination) }
        let collection = sourceKind == .directory
        var request = URLRequest(url: transport.url(for: source.components, collection: collection))
        request.httpMethod = "MOVE"
        request.setValue(transport.url(for: destination.components, collection: collection).absoluteString, forHTTPHeaderField: "Destination")
        request.setValue(policy == .replace ? "T" : "F", forHTTPHeaderField: "Overwrite")
        let reply = try await send(request, path: source)
        switch reply.status {
        case 200 ..< 300 where reply.status != 207: return
        case 404: throw WriteFailure.notFound(source)
        case 412: throw WriteFailure.alreadyExists(destination)
        case 409: throw WriteFailure.notFound(destination)
        default: throw Self.classify(Self.refusal(reply, path: source), at: source)
        }
    }

    private func checkDestination(_ destination: ServicePath, policy: PublishPolicy) async throws {
        let kind: FileEntry.Kind
        do { kind = try await details(destination).kind }
        catch WebDAVError.notFound { return }
        switch policy {
        case .failIfExists: throw WriteFailure.alreadyExists(destination)
        case .replace where kind == .directory: throw WriteFailure.notEmpty(destination)
        case .replace: return
        }
    }

    private func refuseFolder(at destination: ServicePath) async throws {
        do {
            if try await details(destination).kind == .directory { throw WriteFailure.notEmpty(destination) }
        } catch WebDAVError.notFound { return }
    }

    private func delete(_ path: ServicePath, collection: Bool, etag: String?) async throws {
        var request = URLRequest(url: transport.url(for: path.components, collection: collection))
        request.httpMethod = "DELETE"
        if collection { request.setValue("infinity", forHTTPHeaderField: "Depth") }
        let condition = etag.flatMap { $0.hasPrefix("\"") && $0.hasSuffix("\"") && $0.count >= 2 ? $0 : nil }
        if let condition { request.setValue(condition, forHTTPHeaderField: "If-Match") }
        var reply = try await send(request, path: path)
        if reply.status == 501, condition != nil {
            request.setValue(nil, forHTTPHeaderField: "If-Match")
            reply = try await send(request, path: path)
        }
        guard (200 ..< 300).contains(reply.status), reply.status != 207 else {
            throw Self.classify(Self.refusal(reply, path: path), at: path)
        }
    }

    private func publish(_ temporary: ServicePath, to destination: ServicePath, replace: Bool) async throws {
        var request = URLRequest(url: transport.url(for: temporary.components, collection: false))
        request.httpMethod = "MOVE"
        request.setValue(transport.url(for: destination.components, collection: false).absoluteString, forHTTPHeaderField: "Destination")
        request.setValue(replace ? "T" : "F", forHTTPHeaderField: "Overwrite")
        let transport = transport
        let reply: WebDAVTransport.Reply
        do {
            reply = try await Task.detached { try await transport.send(request) }.value
        } catch {
            if WebDAVError.mayHaveBeenSent(error) {
                FilaLog.warning("webdav: publication of \(destination) unanswered; outcome unknown")
                throw WriteFailure.publicationUnknown(destination)
            }
            throw WebDAVError.map(error)
        }
        switch reply.status {
        case 200 ..< 300 where reply.status != 207: return
        case 412: throw WriteFailure.alreadyExists(destination)
        case 409: throw WriteFailure.notFound(destination)
        default: throw Self.classify(Self.refusal(reply, path: destination), at: destination)
        }
    }

    private func discard(_ temporary: ServicePath, interrupted: Bool = false) async {
        var request = URLRequest(url: transport.url(for: temporary.components, collection: false))
        request.httpMethod = "DELETE"
        let transport = transport
        let first = try? await Task.detached { try await transport.send(request) }.value
        if let first, first.isSuccess { return }
        guard interrupted else {
            if first?.status != 404 { FilaLog.warning("webdav: temporary \(temporary) could not be removed") }
            return
        }
        Task.detached {
            for _ in 0 ..< 3 {
                try? await Task.sleep(nanoseconds: 750_000_000)
                if let reply = try? await transport.send(request), reply.isSuccess { return }
            }
        }
    }

    private static func classify(_ error: WebDAVError, at path: ServicePath) -> Error {
        switch error {
        case .notFound: WriteFailure.notFound(path)
        case .alreadyExists: WriteFailure.alreadyExists(path)
        default: error
        }
    }
}
