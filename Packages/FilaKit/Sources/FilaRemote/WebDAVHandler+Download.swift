import Darwin
import FilaProtocol
import Foundation
import UniformTypeIdentifiers

extension WebDAVHandler {
    func get(_ request: HTTPRequest, path: String, on http: HTTPConnection, includeBody: Bool) async throws -> Int {
        let details = try await service.details(of: path)
        if details.node.isNavigable { return try await index(on: http, includeBody: includeBody) }
        guard (details.node.link?.resolvedKind ?? details.node.kind) == .regular else { return try await sendStatus(http, 403) }
        if let side = Self.thumbnailSide(in: request.target) {
            return try await thumbnail(path: path, side: side, node: details.node, on: http, includeBody: includeBody)
        }

        let descriptor = try await service.open(path, flags: O_RDONLY | O_NONBLOCK, mode: 0)
        defer { close(descriptor) }
        var found = stat()
        guard fstat(descriptor, &found) == 0 else { throw FilaFailure(code: .operationFailed, systemError: errno, path: path) }
        guard found.st_mode & S_IFMT == S_IFREG, found.st_size >= 0 else { return try await sendStatus(http, 403) }
        let size = Int64(found.st_size)
        let modified = Double(found.st_mtimespec.tv_sec) + Double(found.st_mtimespec.tv_nsec) / 1_000_000_000

        var headers = [
            ("Accept-Ranges", "bytes"),
            ("Content-Type", Self.contentType(of: path)),
            ("Content-Disposition", "attachment"),
            ("Content-Security-Policy", "sandbox; default-src 'none'"),
            ("Last-Modified", HTTPDate.rfc1123(modified)),
            ("ETag", DAVXML.entityTag(inode: UInt64(found.st_ino), size: size, modified: modified)),
        ]
        var offset: Int64 = 0, count = size, status = 200
        let range = request.header("if-range") == nil ? request.header("range") : nil
        switch ByteRange.parse(range, fileSize: size) {
        case .absent: break
        case let .range(range):
            offset = range.offset
            count = range.count
            status = 206
            headers.append(("Content-Range", "bytes \(offset)-\(offset + count - 1)/\(size)"))
        case .unsatisfiable:
            return try await sendStatus(http, 416, headers: [("Content-Range", "bytes */\(size)")])
        }

        try await stream {
            try await http.write(head(status, headers: headers, contentLength: Int(count)))
            guard includeBody else { return }
            try await send(descriptor: descriptor, offset: offset, count: count, to: http)
        }
        return status
    }

    private func index(on http: HTTPConnection, includeBody: Bool) async throws -> Int {
        guard let webRoot = configuration.webRoot else { return try await sendStatus(http, 404) }
        return try await serveLocal(
            webRoot.appendingPathComponent("index.html"),
            contentType: "text/html; charset=utf-8",
            headers: [("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")],
            on: http,
            includeBody: includeBody,
        )
    }

    func asset(named name: String, on http: HTTPConnection, includeBody: Bool) async throws -> Int {
        if let item = Self.typeIconRequest(name) {
            return try await typeIcon(for: item, on: http, includeBody: includeBody)
        }
        let types = ["js": "text/javascript; charset=utf-8", "css": "text/css; charset=utf-8", "map": "application/json", "png": "image/png"]
        guard let webRoot = configuration.webRoot,
              let contentType = types[(name as NSString).pathExtension.lowercased()]
        else { return try await sendStatus(http, 404) }
        return try await serveLocal(webRoot.appendingPathComponent(name), contentType: contentType, headers: [], on: http, includeBody: includeBody)
    }

    private func serveLocal(_ url: URL, contentType: String, headers: [(String, String)], on http: HTTPConnection, includeBody: Bool) async throws -> Int {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return try await sendStatus(http, 404) }
        defer { close(descriptor) }
        var found = stat()
        guard fstat(descriptor, &found) == 0, found.st_mode & S_IFMT == S_IFREG else { return try await sendStatus(http, 404) }
        let size = Int64(found.st_size)
        try await stream {
            try await http.write(head(200, headers: [("Content-Type", contentType), ("Cache-Control", "no-cache")] + headers, contentLength: Int(size)))
            guard includeBody else { return }
            try await send(descriptor: descriptor, offset: 0, count: size, to: http)
        }
        return 200
    }

    private func send(descriptor: Int32, offset: Int64, count: Int64, to http: HTTPConnection) async throws {
        var buffer = [UInt8](repeating: 0, count: HTTPConnection.chunkByteCount)
        var sent: Int64 = 0
        while sent < count {
            let want = Int(min(Int64(buffer.count), count - sent))
            let got = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, want, off_t(offset + sent)) }
            if got < 0 {
                if errno == EINTR { continue }
                throw FilaFailure(code: .operationFailed, systemError: errno)
            }
            if got == 0 { throw HTTPFailure.closed }
            try await http.write(Data(buffer[0 ..< got]))
            sent += Int64(got)
        }
    }

    static func contentType(of path: String) -> String {
        let ext = (path as NSString).pathExtension
        guard !ext.isEmpty, let mime = UTType(filenameExtension: ext)?.preferredMIMEType else { return "application/octet-stream" }
        return mime
    }
}
