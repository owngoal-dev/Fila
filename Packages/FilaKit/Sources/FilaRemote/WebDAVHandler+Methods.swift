import Darwin
import FilaFileOps
import FilaProtocol
import Foundation

extension WebDAVHandler {
    func options(on http: HTTPConnection) async throws -> Int {
        // MS-Author-Via: DAV is required for macOS Finder to mount writable.
        try await sendStatus(http, 200, headers: [
            ("Allow", Self.allowedMethods),
            ("Accept-Ranges", "bytes"),
            ("MS-Author-Via", "DAV"),
        ])
    }

    func propfind(_ request: HTTPRequest, path: String, on http: HTTPConnection) async throws -> Int {
        guard request.depth == "0" || request.depth == "1" else {
            return try await sendStatus(
                http, 403,
                headers: [("Content-Type", "application/xml; charset=\"utf-8\"")],
                body: Data(DAVXML.finiteDepthError.utf8),
            )
        }
        let details = try await service.details(of: path)
        let isCollection = details.node.isNavigable
        let children = request.depth == "1" && isCollection ? try await service.list(path) : []

        try await stream {
            try await http.write(head(207, headers: [("Content-Type", "application/xml; charset=\"utf-8\"")], contentLength: nil))
            try await http.write(Data(DAVXML.multistatusOpen.utf8))
            try await http.write(Data(DAVXML.response(
                href: RemotePath.href(for: path, root: configuration.root, isCollection: isCollection),
                node: details.node,
                isCollection: isCollection,
            ).utf8))

            var batch = ""
            for entry in children {
                batch += DAVXML.response(
                    href: RemotePath.href(for: RemotePath.join(path, entry.name), root: configuration.root, isCollection: entry.isNavigable),
                    node: entry,
                    isCollection: entry.isNavigable,
                )
                if batch.utf8.count >= 64 * 1024 {
                    try await http.write(Data(batch.utf8))
                    batch = ""
                }
            }
            try await http.write(Data(batch.utf8))
            try await http.write(Data(DAVXML.multistatusClose.utf8))
            try await http.finishResponse()
        }
        return 207
    }

    func put(_ request: HTTPRequest, path requested: String, on http: HTTPConnection) async throws -> Int {
        var path = requested
        let named = try? await service.details(of: requested)
        if named?.node.kind == .symbolicLink {
            guard let resolved = await service.resolvedPath(of: requested), await isServed(resolved) else {
                return try await sendStatus(http, 403, close: true)
            }
            path = resolved
        }
        let parent = RemotePath.parent(of: path)
        guard let holder = try? await service.details(of: parent), holder.node.isNavigable else {
            return try await sendStatus(http, 409)
        }
        let exclusive: Bool
        if let condition = request.header("if-none-match") {
            guard condition.trimmed == "*" else { return try await sendStatus(http, 412, close: true) }
            exclusive = true
        } else {
            exclusive = false
        }
        let existing = try? await service.details(of: path)
        if exclusive && (existing != nil || named != nil) { return try await sendStatus(http, 412, close: true) }
        if let existing, existing.node.isNavigable {
            return try await sendStatus(http, 405, headers: [("Allow", Self.allowedMethods)])
        }
        guard request.isChunked || request.contentLength != nil else { return try await sendStatus(http, 411, close: true) }
        if request.expectsContinue { try await http.write(head(100, contentLength: nil)) }

        let temporary = RemotePath.join(parent, ".fila-tmp-\(UUID().uuidString)")
        let descriptor = try await service.open(temporary, flags: O_CREAT | O_EXCL | O_WRONLY, mode: 0o600)

        // Close descriptor exactly once before awaiting replaceItem so the fd number cannot be double-closed.
        do {
            let sink: (Data) throws -> Void = { try Self.write($0, to: descriptor) }
            if request.isChunked {
                try await http.drainChunkedBody(into: sink)
            } else {
                try await http.drainBody(count: request.contentLength ?? 0, into: sink)
            }
            while fsync(descriptor) != 0 {
                if errno != EINTR { throw FilaFailure(code: .operationFailed, systemError: errno, path: path) }
            }
        } catch {
            close(descriptor)
            await discard(temporary)
            throw error
        }
        close(descriptor)

        do {
            if exclusive {
                try await service.setAttributes(.newItemDefaults, at: temporary)
                try await service.rename(temporary, to: path, exclusive: true)
            } else {
                try await service.replaceItem(at: path, withTemporary: temporary)
            }
        } catch {
            await discard(temporary)
            throw error
        }
        return try await sendStatus(http, existing == nil ? 201 : 204)
    }

    private func discard(_ temporary: String) async {
        try? await service.run(JobRequest(kind: .delete, sources: [temporary]))
    }

    func delete(_: HTTPRequest, path: String, on http: HTTPConnection) async throws -> Int {
        guard path != configuration.root else { return try await sendStatus(http, 403) }
        _ = try await service.details(of: path)
        try await service.run(JobRequest(kind: .delete, sources: [path], useTrash: false))
        return try await sendStatus(http, 204)
    }

    func mkcol(_: HTTPRequest, path: String, on http: HTTPConnection) async throws -> Int {
        guard let holder = try? await service.details(of: RemotePath.parent(of: path)), holder.node.isNavigable else {
            return try await sendStatus(http, 409)
        }
        do {
            try await service.create(.directory, at: path)
        } catch let failure as FilaFailure where failure.systemError == EEXIST {
            return try await sendStatus(http, 405, headers: [("Allow", Self.allowedMethods)])
        }
        return try await sendStatus(http, 201)
    }

    func move(_ request: HTTPRequest, path: String, on http: HTTPConnection) async throws -> Int {
        guard let destination = destination(of: request) else { return try await sendStatus(http, 400) }
        guard path != configuration.root, destination != configuration.root, await isServed(destination) else {
            return try await sendStatus(http, 403)
        }
        let occupied = await exists(destination)
        guard request.allowsOverwrite || !occupied else { return try await sendStatus(http, 412) }
        do {
            try await service.rename(path, to: destination, exclusive: !request.allowsOverwrite)
        } catch let failure as FilaFailure where failure.systemError == EEXIST {
            return try await sendStatus(http, 412)
        } catch let failure as FilaFailure where failure.systemError == EINVAL {
            return try await sendStatus(http, 403)
        } catch let failure as FilaFailure where failure.systemError == EXDEV {
            try await transfer(.move, from: path, to: destination, overwrite: request.allowsOverwrite)
        }
        return try await sendStatus(http, occupied ? 204 : 201)
    }

    func copy(_ request: HTTPRequest, path: String, on http: HTTPConnection) async throws -> Int {
        guard let destination = destination(of: request) else { return try await sendStatus(http, 400) }
        guard destination != configuration.root, await isServed(destination) else { return try await sendStatus(http, 403) }
        let occupied = await exists(destination)
        guard request.allowsOverwrite || !occupied else { return try await sendStatus(http, 412) }
        try await transfer(.copy, from: path, to: destination, overwrite: request.allowsOverwrite)
        return try await sendStatus(http, occupied ? 204 : 201)
    }

    private func exists(_ path: String) async -> Bool { await (try? service.details(of: path)) != nil }

    private func transfer(_ kind: FilaJobKind, from source: String, to destination: String, overwrite: Bool) async throws {
        let staging = RemotePath.join(RemotePath.parent(of: destination), ".fila-dav-\(UUID().uuidString)")
        let staged = RemotePath.join(staging, RemotePath.name(of: source))
        try await service.create(.directory, at: staging)
        do {
            try await service.run(JobRequest(kind: kind, sources: [source], destination: staging))
            try await service.rename(staged, to: destination, exclusive: !overwrite)
        } catch {
            await unstage(staged, back: kind == .move ? source : nil, removing: staging)
            throw error
        }
        try? await service.run(JobRequest(kind: .delete, sources: [staging]))
    }

    private func unstage(_ staged: String, back origin: String?, removing staging: String) async {
        if let origin, await !isAbsent(staged) {
            do {
                try await service.rename(staged, to: origin, exclusive: true)
            } catch {
                if await exists(origin) {
                    log("Unable to finish the move. A complete copy is in \(staged), and \(origin) may be incomplete.")
                } else {
                    log("Unable to finish the move. Your files are in \(staged).")
                }
                return
            }
        }
        try? await service.run(JobRequest(kind: .delete, sources: [staging]))
    }

    private func isAbsent(_ path: String) async -> Bool {
        do { _ = try await service.details(of: path); return false }
        catch let failure as FilaFailure { return failure.systemError == ENOENT }
        catch { return false }
    }

    private func destination(of request: HTTPRequest) -> String? {
        guard let header = request.header("destination") else { return nil }
        if !header.hasPrefix("/") {
            guard let target = URLComponents(string: header),
                  let host = request.header("host"),
                  let local = URLComponents(string: "http://" + host),
                  target.scheme?.lowercased() == "http",
                  target.user == nil, target.password == nil, target.query == nil, target.fragment == nil,
                  let targetHost = target.host, let localHost = local.host,
                  targetHost.lowercased() == localHost.lowercased(),
                  (target.port ?? 80) == (local.port ?? 80) else { return nil }
        } else if header.hasPrefix("//") {
            return nil
        }
        return RemotePath.filesystemPath(for: header, root: configuration.root)
    }

    func stream(_ body: () async throws -> Void) async throws {
        do { try await body() } catch { throw HTTPFailure.closed }
    }

    static func write(_ data: Data, to descriptor: Int32) throws {
        try StorageSpace.requireAvailable(Int64(data.count), descriptor: descriptor)
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let put = Darwin.write(descriptor, base + written, raw.count - written)
                if put < 0 {
                    if errno == EINTR { continue }
                    throw FilaFailure(code: .operationFailed, systemError: errno)
                }
                if put == 0 { throw FilaFailure(code: .operationFailed, systemError: ENOSPC) }
                written += put
            }
        }
    }
}
