import FilaProtocol
import Foundation
import NIOHTTP1

struct WebDAVHandler {
    let service: RemoteFileService
    let configuration: WebDAVServer.Configuration
    let nonces: DigestNonces
    let log: @Sendable (String) -> Void
    let signedIn: @Sendable () -> Void

    static let discardableBodyByteCount = 1 * 1024 * 1024
    static let allowedMethods = "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, COPY, MOVE, PROPFIND"
    static let assetPrefix = "/_fila/"

    func serve(_ http: HTTPConnection) async {
        while true {
            do {
                guard let request = try await http.readRequest() else { return }
                let keepsConnection = try await handle(request, on: http)
                try await http.finishResponse()
                guard keepsConnection else { return }
            } catch {
                return
            }
        }
    }

    private func handle(_ request: HTTPRequest, on http: HTTPConnection) async throws -> Bool {
        guard isAuthorized(request) else {
            log("\(request.method) \(request.target) — could not sign in")
            try await respond(
                http, 401,
                headers: HTTPAuthentication.challenges(nonces: nonces, for: request).map { ("WWW-Authenticate", $0) },
                close: true,
            )
            return false
        }
        signedIn()

        guard Self.hasSameOrigin(request) else {
            try await respond(http, 403, close: true)
            return false
        }

        if request.method != "PUT" {
            guard try await discardBody(request, on: http) else {
                try await respond(http, 413, close: true)
                return false
            }
        }

        if let name = Self.assetName(request.target), request.method == "GET" || request.method == "HEAD" {
            let status = try await asset(named: name, on: http, includeBody: request.method == "GET")
            log("\(request.method) \(request.target) → \(status)")
            return request.wantsKeepAlive
        }

        let survivesFailure = request.wantsKeepAlive && request.method != "PUT"
        guard let path = RemotePath.filesystemPath(for: request.target, root: configuration.root) else {
            log("\(request.method) \(request.target) — the path is not valid")
            try await respond(http, 400, close: request.method == "PUT")
            return survivesFailure
        }
        guard await isServed(path) else {
            log("\(request.method) \(request.target) — not allowed")
            try await respond(http, 403, close: request.method == "PUT")
            return survivesFailure
        }

        let status: Int
        do {
            status = try await route(request, path: path, on: http)
        } catch let failure as FilaFailure {
            let code = Self.status(for: failure)
            log("\(request.method) \(request.target) → \(code)")
            try await respond(http, code, close: !survivesFailure)
            return survivesFailure
        } catch is HTTPFailure {
            throw HTTPFailure.closed
        } catch {
            log("\(request.method) \(request.target) — request failed")
            try await respond(http, 500, close: !survivesFailure)
            return survivesFailure
        }

        log("\(request.method) \(request.target) → \(status)")
        return status >= 400 ? survivesFailure : request.wantsKeepAlive
    }

    private func route(_ request: HTTPRequest, path: String, on http: HTTPConnection) async throws -> Int {
        let mutates = ["PUT", "DELETE", "MKCOL", "MOVE", "COPY"].contains(request.method)
        let unsupportedCondition = request.header("if") != nil
            || request.header("if-match") != nil
            || request.header("if-unmodified-since") != nil
            || (request.method != "PUT" && request.header("if-none-match") != nil)
        if mutates, unsupportedCondition {
            return try await sendStatus(http, 501, close: request.method == "PUT")
        }
        switch request.method {
        case "OPTIONS": return try await options(on: http)
        case "PROPFIND": return try await propfind(request, path: path, on: http)
        case "GET", "HEAD": return try await get(request, path: path, on: http, includeBody: request.method == "GET")
        case "PUT": return try await put(request, path: path, on: http)
        case "DELETE": return try await delete(request, path: path, on: http)
        case "MKCOL": return try await mkcol(request, path: path, on: http)
        case "MOVE": return try await move(request, path: path, on: http)
        case "COPY": return try await copy(request, path: path, on: http)
        default: return try await sendStatus(http, 405, headers: [("Allow", Self.allowedMethods)])
        }
    }

    static func assetName(_ target: String) -> String? {
        guard target.hasPrefix(assetPrefix) else { return nil }
        let name = target.dropFirst(assetPrefix.count)
        guard let first = name.first, first != ".",
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") })
        else { return nil }
        return String(name)
    }

    static func hasSameOrigin(_ request: HTTPRequest) -> Bool {
        guard let origin = request.header("origin") else {
            return request.header("sec-fetch-site")?.lowercased() != "cross-site"
        }
        guard let host = request.header("host"),
              let source = URLComponents(string: origin),
              let destination = URLComponents(string: "http://" + host),
              source.scheme?.lowercased() == "http",
              source.user == nil, source.password == nil, source.query == nil, source.fragment == nil, source.path.isEmpty,
              destination.user == nil, destination.password == nil, destination.query == nil, destination.fragment == nil, destination.path.isEmpty,
              let sourceHost = source.host, let targetHost = destination.host,
              sourceHost.lowercased() == targetHost.lowercased(),
              (source.port ?? 80) == (destination.port ?? 80) else { return false }
        return true
    }

    func isAuthorized(_ request: HTTPRequest) -> Bool {
        HTTPAuthentication.isAuthorized(request, username: configuration.username, password: configuration.password, nonces: nonces)
    }

    func isServed(_ path: String) async -> Bool {
        guard configuration.root != "/" else { return true }
        guard let resolved = await service.resolvedPath(of: path) else { return false }
        return resolved == configuration.root || FilaGuard.isAncestor(configuration.root, of: resolved)
    }

    private func discardBody(_ request: HTTPRequest, on http: HTTPConnection) async throws -> Bool {
        if request.isChunked {
            var seen = 0
            do {
                try await http.drainChunkedBody { chunk in
                    seen += chunk.count
                    guard seen <= Self.discardableBodyByteCount else { throw HTTPFailure.tooLarge }
                }
            } catch HTTPFailure.tooLarge {
                return false
            }
            return true
        }
        guard let length = request.contentLength, length > 0 else { return true }
        guard length <= Self.discardableBodyByteCount else { return false }
        try await http.drainBody(count: length) { _ in }
        return true
    }

    func sendStatus(
        _ http: HTTPConnection, _ status: Int, headers: [(String, String)] = [], body: Data = Data(), close: Bool = false,
    ) async throws -> Int {
        try await respond(http, status, headers: headers, body: body, close: close)
        return status
    }

    func respond(
        _ http: HTTPConnection, _ status: Int, headers: [(String, String)] = [], body: Data = Data(), close: Bool = false,
    ) async throws {
        try await http.write(head(status, headers: headers, contentLength: body.count, close: close))
        try await http.write(body)
    }

    func head(_ status: Int, headers: [(String, String)] = [], contentLength: Int?, close: Bool = false) -> HTTPResponseHead {
        var fields = HTTPHeaders(headers)
        fields.add(name: "Date", value: HTTPDate.rfc1123(Date().timeIntervalSince1970))
        fields.add(name: "DAV", value: "1")
        fields.add(name: "X-Content-Type-Options", value: "nosniff")
        fields.add(name: "X-Frame-Options", value: "DENY")
        fields.add(name: "Cache-Control", value: "no-store")
        if status >= 200, status != 204, status != 304 {
            if let contentLength {
                fields.add(name: "Content-Length", value: String(contentLength))
            } else {
                fields.add(name: "Transfer-Encoding", value: "chunked")
            }
        }
        if close { fields.add(name: "Connection", value: "close") }
        return HTTPResponseHead(version: .http1_1, status: HTTPResponseStatus(statusCode: status), headers: fields)
    }

    static func status(for failure: FilaFailure) -> Int {
        switch failure.code {
        case .success: return 200
        case .notFound: return 404
        case .protectedPath, .notPermitted, .wrongPassword: return 403
        case .cancelled: return 500
        case .invalidRequest: return 400
        case .operationFailed: break
        }
        switch failure.systemError {
        case ENOENT: return 404
        case EEXIST, ENOTEMPTY: return 412
        case EACCES, EPERM, EROFS: return 403
        case ENOSPC, EDQUOT: return 507
        case ENOTDIR, ELOOP: return 409
        case EISDIR: return 405
        case ENAMETOOLONG: return 400
        default: return 500
        }
    }
}
