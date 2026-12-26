import Darwin
import FilaProtocol
@testable import FilaRemote
import Foundation
import NIOCore
import Testing

final class Harness {
    let scratch = Scratch(), web = Scratch()
    let server: WebDAVServer
    let port: UInt16
    let user = "fila", password = "s3cret"
    private let session = URLSession(configuration: .ephemeral)

    init(
        service: RemoteFileService = LocalService(),
        ioTimeout: TimeAmount = .seconds(HTTPConnection.readTimeoutSeconds),
        webRoot: String? = nil,
        typeIcon: (@Sendable (String, Bool) async -> Data?)? = nil,
    ) async throws {
        web.file("index.html", contents: "<!doctype html><script src=\"/_fila/app.js\"></script>")
        web.file("app.js", contents: "console.log('fila')")
        web.file(".secret.js", contents: "hidden")
        server = WebDAVServer(service: service, ioTimeout: ioTimeout)
        try server.start(.init(
            port: 0, username: user, password: password, root: scratch.root, advertisesBonjour: false,
            webRoot: URL(fileURLWithPath: webRoot ?? web.root, isDirectory: true), typeIcon: typeIcon,
        ))
        var found: UInt16?
        for _ in 0 ..< 100 {
            if case let .running(port) = server.status { found = port; break }
            if case let .failed(reason) = server.status { throw HarnessFailure.listener(reason) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let found else { throw HarnessFailure.listener("never became ready") }
        port = found
    }

    deinit { server.stop() }

    enum HarnessFailure: Error { case listener(String), badURL }

    struct Reply {
        let status: Int, headers: [String: String], body: Data
        var text: String { String(decoding: body, as: UTF8.self) }
        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    func send(_ method: String, _ target: String, headers: [String: String] = [:], body: Data? = nil, authorized: Bool = true) async throws -> Reply {
        guard var components = URLComponents(string: "http://127.0.0.1:\(port)"),
              let requestTarget = URLComponents(string: target),
              requestTarget.scheme == nil, requestTarget.host == nil, requestTarget.fragment == nil,
              requestTarget.percentEncodedPath.hasPrefix("/")
        else { throw HarnessFailure.badURL }
        components.percentEncodedPath = requestTarget.percentEncodedPath
        components.percentEncodedQuery = requestTarget.percentEncodedQuery
        guard let url = components.url else { throw HarnessFailure.badURL }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if authorized { request.setValue("Basic \(Data("\(user):\(password)".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let (data, response) = try await session.data(for: request)
        let http = response as! HTTPURLResponse
        var fields: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { fields[name.lowercased()] = value }
        }
        return Reply(status: http.statusCode, headers: fields, body: data)
    }

    func destination(_ path: String) -> String { "http://127.0.0.1:\(port)\(path)" }
}

final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int64] = []
    func note(_ received: Int64) { lock.withLock { values.append(received) } }
    var last: Int64? { lock.withLock { values.last } }
    var all: [Int64] { lock.withLock { values } }
}

@Suite("WebDAV over a real socket", .serialized)
struct ServerTests {
    @Test
    func `Long backend jobs do not consume the socket idle timeout`() async throws {
        let harness = try await Harness(service: LocalService(jobDelayNanoseconds: 600_000_000), ioTimeout: .milliseconds(250))
        harness.scratch.file("original.txt", contents: "complete")
        let reply = try await harness.send("COPY", "/original.txt", headers: ["Destination": harness.destination("/copy.txt"), "Overwrite": "F"])
        #expect(reply.status == 201 && harness.scratch.contents("original.txt") == "complete" && harness.scratch.contents("copy.txt") == "complete")
    }

    @Test(arguments: [UInt64(0), 1_000_000, 10_000_000])
    func `Cancelled startup callbacks cannot stop a later sharing session`(delay: UInt64) async throws {
        let scratch = Scratch(), server = WebDAVServer(service: LocalService())
        defer { server.stop() }
        let config = WebDAVServer.Configuration(port: 0, username: "fila", password: "test", root: scratch.root, advertisesBonjour: false)
        for _ in 0 ..< 5 {
            try server.start(config)
            if delay > 0 { try await Task.sleep(nanoseconds: delay) }
            server.stop()
            #expect(server.status == .stopped)
        }
        try server.start(config)
        for _ in 0 ..< 100 where !server.isRunning { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(server.isRunning)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(server.isRunning)
    }

    @Test
    func `Refuses everything without credentials, and says how to send them`() async throws {
        let harness = try await Harness()
        let reply = try await harness.send("OPTIONS", "/", authorized: false)
        let challenge = reply.header("www-authenticate") ?? ""
        #expect(reply.status == 401 && challenge.contains("Digest") && challenge.contains("Basic"))
    }

    @Test
    func `OPTIONS does not advertise unsupported locking`() async throws {
        let harness = try await Harness()
        let reply = try await harness.send("OPTIONS", "/")
        #expect(reply.status == 200 && reply.header("dav") == "1" && reply.header("ms-author-via") == "DAV")
        #expect(reply.header("allow")?.contains("LOCK") == false && reply.header("allow")?.contains("PROPFIND") == true)
    }

    @Test
    func `PROPFIND lists a directory at depth 1 and only itself at depth 0`() async throws {
        let harness = try await Harness()
        harness.scratch.file("readme.txt", contents: "hello"); harness.scratch.directory("folder")

        let deep = try await harness.send("PROPFIND", "/", headers: ["Depth": "1"])
        #expect(deep.status == 207 && deep.text.contains("readme.txt") && deep.text.contains("<D:collection/>") && deep.text.contains("<D:getcontentlength>5</D:getcontentlength>"))

        let shallow = try await harness.send("PROPFIND", "/", headers: ["Depth": "0"])
        #expect(shallow.status == 207 && !shallow.text.contains("readme.txt"))

        let infinite = try await harness.send("PROPFIND", "/", headers: ["Depth": "infinity"])
        #expect(infinite.status == 403 && infinite.text.contains("propfind-finite-depth"))
        #expect(try await harness.send("PROPFIND", "/nope", headers: ["Depth": "0"]).status == 404)
    }

    @Test
    func `A name with markup and spaces survives the listing and the fetch`() async throws {
        let harness = try await Harness()
        harness.scratch.file("a & b <c>.txt", contents: "awkward")
        let listing = try await harness.send("PROPFIND", "/", headers: ["Depth": "1"])
        #expect(listing.text.contains("a &amp; b &lt;c&gt;.txt") && listing.text.contains("/a%20%26%20b%20%3Cc%3E.txt"))
        #expect(try await harness.send("GET", "/a%20%26%20b%20%3Cc%3E.txt").text == "awkward")
    }

    @Test
    func `GET streams a file, and a Range gets exactly that window`() async throws {
        let harness = try await Harness()
        harness.scratch.file("data.bin", contents: "0123456789")

        let whole = try await harness.send("GET", "/data.bin")
        #expect(whole.status == 200 && whole.text == "0123456789" && whole.header("accept-ranges") == "bytes")
        let tag = try #require(whole.header("etag"))
        #expect(tag.hasPrefix("W/\""))
        #expect(try await harness.send("PROPFIND", "/data.bin", headers: ["Depth": "0"]).text.contains("<D:getetag>\(tag)</D:getetag>"))

        let part = try await harness.send("GET", "/data.bin", headers: ["Range": "bytes=2-5"])
        #expect(part.status == 206 && part.text == "2345" && part.header("content-range") == "bytes 2-5/10")
        #expect(try await harness.send("GET", "/data.bin", headers: ["Range": "bytes=99-"]).status == 416)

        for validator in [tag, "\"earlier-version\""] {
            let resumed = try await harness.send("GET", "/data.bin", headers: ["Range": "bytes=2-5", "If-Range": validator])
            #expect(resumed.status == 200 && resumed.text == whole.text && resumed.header("content-range") == nil)
        }
    }

    @Test
    func `Unsupported conditional mutations preserve the original file`() async throws {
        let harness = try await Harness()
        harness.scratch.file("keep.txt", contents: "original")
        for method in ["PUT", "DELETE", "MOVE", "COPY"] {
            let reply = try await harness.send(
                method, "/keep.txt",
                headers: ["If-Match": "\"prior-version\"", "Destination": "/changed.txt"],
                body: method == "PUT" ? Data("replacement".utf8) : nil,
            )
            #expect(reply.status == 501 && harness.scratch.contents("keep.txt") == "original" && !harness.scratch.exists("changed.txt"))
        }
        let dated = try await harness.send("PUT", "/keep.txt", headers: ["If-Unmodified-Since": "Thu, 01 Jan 1970 00:00:00 GMT"], body: Data("replacement".utf8))
        #expect(dated.status == 501 && harness.scratch.contents("keep.txt") == "original")
    }

    @Test
    func `A big file comes back byte for byte`() async throws {
        let harness = try await Harness(), contents = String(repeating: "fila-", count: 200_000)
        harness.scratch.file("big.txt", contents: contents)
        let reply = try await harness.send("GET", "/big.txt")
        #expect(reply.status == 200 && reply.body.count == contents.utf8.count && reply.text == contents)
    }

    @Test
    func `HEAD sends no body, and the connection stays usable after it`() async throws {
        let harness = try await Harness()
        harness.scratch.file("one.txt", contents: "body")
        for target in ["/", "/one.txt"] {
            let head = try await harness.send("HEAD", target)
            #expect(head.status == 200 && head.body.isEmpty)
            let next = try await harness.send("GET", "/one.txt")
            #expect(next.status == 200 && next.text == "body")
        }
    }

    @Test
    func `A name with a control character does not take the listing down with it`() async throws {
        let harness = try await Harness()
        harness.scratch.file("bell\u{01}name.txt", contents: "x"); harness.scratch.file("ordinary.txt", contents: "y")
        let listing = try await harness.send("PROPFIND", "/", headers: ["Depth": "1"])
        #expect(listing.status == 207)
        _ = try XMLDocument(data: listing.body, options: [])
        #expect(listing.text.contains("ordinary.txt"))
    }

    @Test
    func `GET on a directory is a page a browser can use`() async throws {
        let harness = try await Harness()
        harness.scratch.file("one.txt"); harness.scratch.directory("two")
        let reply = try await harness.send("GET", "/")
        #expect(reply.status == 200 && reply.header("content-type")?.contains("text/html") == true && reply.text.contains("<!doctype html>"))
        #expect(reply.header("content-security-policy")?.contains("frame-ancestors 'none'") == true && reply.header("content-security-policy")?.contains("unsafe-inline") == false)
    }

    @Test
    func `Frontend assets come from the web root and nothing else does`() async throws {
        let harness = try await Harness()
        harness.scratch.directory("_fila"); harness.scratch.file("_fila/shared.txt", contents: "the user's file")

        let script = try await harness.send("GET", "/_fila/app.js")
        #expect(script.status == 200 && script.header("content-type")?.contains("text/javascript") == true && script.text == "console.log('fila')" && script.header("content-disposition") == nil)
        let head = try await harness.send("HEAD", "/_fila/app.js")
        #expect(head.status == 200 && head.header("content-length") == "\(script.body.count)")

        for target in ["/_fila/.secret.js", "/_fila/missing.js", "/_fila/index.html", "/_fila/..%2Findex.html", "/_fila/a/b.js"] {
            let reply = try await harness.send("GET", target)
            #expect(reply.status != 200 && !reply.text.contains("fila"), "\(target)")
        }

        let listing = try await harness.send("PROPFIND", "/_fila/", headers: ["Depth": "1"])
        #expect(listing.status == 207 && listing.text.contains("shared.txt"))
        #expect(try await harness.send("DELETE", "/_fila/shared.txt").status == 204 && !harness.scratch.exists("_fila/shared.txt"))
    }

    @Test
    func `A thumbnail is a PNG of a file, and only of a file`() async throws {
        let harness = try await Harness()
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=="))
        try png.write(to: URL(fileURLWithPath: harness.scratch.path("dot.png")))
        harness.scratch.directory("two")

        let reply = try await harness.send("GET", "/dot.png?thumbnail=32")
        #expect(reply.status == 200 || reply.status == 404)
        if reply.status == 200 {
            #expect(reply.header("content-type") == "image/png" && reply.body.starts(with: [0x89, 0x50, 0x4E, 0x47]) && reply.header("content-disposition") == nil)
        }
        #expect(WebDAVHandler.thumbnailSide(in: "/a.png?thumbnail=9999") == 512)
        #expect(WebDAVHandler.thumbnailSide(in: "/a.png?x=1&thumbnail=") == 64)
        #expect(WebDAVHandler.thumbnailSide(in: "/a.png?thumb=1") == nil)

        let directory = try await harness.send("GET", "/two/?thumbnail=32")
        #expect(directory.status == 200 && directory.header("content-type")?.contains("text/html") == true)
        #expect(try await harness.send("GET", "/missing.png?thumbnail=32").status == 404)
        #expect(try await harness.send("GET", "/dot.png").body == png)
    }

    @Test
    func `A row icon is the app's picture of the type the name asks for`() async throws {
        let harness = try await Harness(typeIcon: { name, isDir in Data("\(isDir ? "dir" : "file"):\(name)".utf8) })
        let folder = try await harness.send("GET", "/_fila/icon-dir.png")
        #expect(folder.status == 200 && folder.header("content-type") == "image/png" && folder.body == Data("dir:x".utf8))
        #expect(try await harness.send("GET", "/_fila/icon-dir-app.png").body == Data("dir:x.app".utf8))
        #expect(try await harness.send("GET", "/_fila/icon-file-pdf.png").body == Data("file:x.pdf".utf8))
        for target in ["/_fila/icon-.png", "/_fila/icon-file-.png", "/_fila/icon-file-tar-gz.png", "/_fila/icon-link.png"] {
            #expect(try await harness.send("GET", target).status == 404, "\(target)")
        }
        let bare = try await Harness()
        #expect(try await bare.send("GET", "/_fila/icon-dir.png").status == 404)
    }

    @Test
    func `Without a web root the DAV protocol is intact and the page is absent`() async throws {
        let server = WebDAVServer(service: LocalService()), scratch = Scratch()
        try server.start(.init(port: 0, username: "fila", password: "s3cret", root: scratch.root, advertisesBonjour: false))
        defer { server.stop() }
        var port: UInt16?
        for _ in 0 ..< 100 {
            if case let .running(found) = server.status { port = found; break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let boundPort = try #require(port)
        var request = try URLRequest(url: #require(URL(string: "http://127.0.0.1:\(boundPort)/")))
        request.setValue("Basic \(Data("fila:s3cret".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 404)
        request.httpMethod = "PROPFIND"; request.setValue("0", forHTTPHeaderField: "Depth")
        let (_, dav) = try await URLSession(configuration: .ephemeral).data(for: request)
        #expect((dav as? HTTPURLResponse)?.statusCode == 207)
    }

    @Test
    func `A Continue handshake completes a streamed upload`() async throws {
        let harness = try await Harness()
        let reply = try await harness.send("PUT", "/continue.txt", headers: ["Expect": "100-continue"], body: Data("complete".utf8))
        #expect(reply.status == 201 && harness.scratch.contents("continue.txt") == "complete")
    }

    @Test
    func `Concurrent browser uploads publish exactly one complete file`() async throws {
        let harness = try await Harness()
        let left = Data(repeating: 65, count: 2 * 1024 * 1024), right = Data(repeating: 66, count: 2 * 1024 * 1024)
        async let first = harness.send("PUT", "/race.bin", headers: ["If-None-Match": "*"], body: left)
        async let second = harness.send("PUT", "/race.bin", headers: ["If-None-Match": "*"], body: right)
        let replies = try await [first, second]
        #expect(replies.map(\.status).sorted() == [201, 412])
        let saved = try Data(contentsOf: URL(fileURLWithPath: harness.scratch.path("race.bin")))
        #expect(saved == left || saved == right)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.scratch.root) == ["race.bin"])
    }

    @Test
    func `Browser writes require the listener origin and existing uploads survive`() async throws {
        let harness = try await Harness()
        harness.scratch.file("keep.txt", contents: "original")
        let origin = "http://127.0.0.1:\(harness.port)"
        #expect(try await harness.send("PUT", "/keep.txt", headers: ["Origin": "http://other.example"], body: Data("changed".utf8)).status == 403)
        #expect(try await harness.send("PUT", "/keep.txt", headers: ["Origin": origin, "If-None-Match": "*"], body: Data("changed".utf8)).status == 412)
        #expect(harness.scratch.contents("keep.txt") == "original")
        #expect(try await harness.send("PUT", "/new.txt", headers: ["Origin": origin, "If-None-Match": "*"], body: Data("new".utf8)).status == 201)
        #expect(try await harness.send("DELETE", "/keep.txt", headers: ["Origin": "null"]).status == 403 && harness.scratch.exists("keep.txt"))
    }

    @Test
    func `A named pipe is refused without opening a blocking file stream`() async throws {
        let harness = try await Harness()
        #expect(mkfifo(harness.scratch.path("pipe"), 0o600) == 0)
        #expect(try await harness.send("GET", "/pipe").status == 403)
    }

    @Test
    func `Shared HTML downloads without executing as the authenticated web application`() async throws {
        let harness = try await Harness()
        harness.scratch.file("page.html", contents: "<script>document.title='file'</script>")
        let reply = try await harness.send("GET", "/page.html")
        #expect(reply.status == 200 && reply.header("content-disposition") == "attachment")
        #expect(reply.header("content-security-policy")?.contains("sandbox") == true && reply.header("x-content-type-options") == "nosniff")
    }

    @Test
    func `PUT creates, then replaces, and the bytes land on disk`() async throws {
        let harness = try await Harness()
        #expect(try await harness.send("PUT", "/note.txt", body: Data("first".utf8)).status == 201 && harness.scratch.contents("note.txt") == "first")
        var found = stat()
        #expect(lstat(harness.scratch.path("note.txt"), &found) == 0 && found.st_mode & 0o777 == 0o777)

        #expect(chmod(harness.scratch.path("note.txt"), 0o640) == 0)
        #expect(try await harness.send("PUT", "/note.txt", body: Data("second".utf8)).status == 204 && harness.scratch.contents("note.txt") == "second")
        #expect(lstat(harness.scratch.path("note.txt"), &found) == 0 && found.st_mode & 0o777 == 0o640)

        #expect(try await harness.send("PUT", "/missing/note.txt", body: Data("x".utf8)).status == 409 && !harness.scratch.exists("missing"))
    }

    @Test
    func `PUT leaves no temporary behind when it fails`() async throws {
        let harness = try await Harness()
        harness.scratch.directory("folder")
        #expect(try await harness.send("PUT", "/folder", body: Data("x".utf8)).status == 405)
        #expect(try !FileManager.default.contentsOfDirectory(atPath: harness.scratch.root).contains { $0.hasPrefix(".fila-tmp-") })
    }

    @Test
    func `MKCOL makes one directory and refuses to make two`() async throws {
        let harness = try await Harness()
        #expect(try await harness.send("MKCOL", "/folder").status == 201 && harness.scratch.exists("folder"))
        #expect(try await harness.send("MKCOL", "/folder").status == 405)
        #expect(try await harness.send("MKCOL", "/a/b").status == 409)
    }

    @Test
    func `MOVE renames, and honours Overwrite: F`() async throws {
        let harness = try await Harness()
        harness.scratch.file("from.txt", contents: "moved"); harness.scratch.file("blocker.txt", contents: "keep")

        #expect(try await harness.send("MOVE", "/from.txt", headers: ["Destination": harness.destination("/to.txt")]).status == 201)
        #expect(harness.scratch.contents("to.txt") == "moved" && !harness.scratch.exists("from.txt"))

        #expect(try await harness.send("MOVE", "/to.txt", headers: ["Destination": harness.destination("/blocker.txt"), "Overwrite": "F"]).status == 412)
        #expect(harness.scratch.contents("blocker.txt") == "keep")

        #expect(try await harness.send("MOVE", "/to.txt", headers: ["Destination": harness.destination("/blocker.txt")]).status == 204)
        #expect(harness.scratch.contents("blocker.txt") == "moved")
    }

    @Test
    func `MOVE of a folder into itself, or of the share itself, is refused rather than failing`() async throws {
        let harness = try await Harness()
        harness.scratch.directory("selfmove"); harness.scratch.directory("selfmove/sub")
        #expect(try await harness.send("MOVE", "/selfmove/", headers: ["Destination": harness.destination("/selfmove/sub/inner/")]).status == 403 && harness.scratch.exists("selfmove/sub"))
        #expect(try await harness.send("MOVE", "/", headers: ["Destination": harness.destination("/elsewhere/")]).status == 403 && harness.scratch.exists("selfmove"))
    }

    @Test
    func `COPY duplicates under a new name and leaves no staging directory`() async throws {
        let harness = try await Harness()
        harness.scratch.file("original.txt", contents: "copy me")
        #expect(try await harness.send("COPY", "/original.txt", headers: ["Destination": harness.destination("/duplicate.txt")]).status == 201)
        #expect(harness.scratch.contents("original.txt") == "copy me" && harness.scratch.contents("duplicate.txt") == "copy me")
        #expect(try !FileManager.default.contentsOfDirectory(atPath: harness.scratch.root).contains { $0.hasPrefix(".fila-dav-") })
    }

    @Test
    func `COPY of a directory takes the tree with it`() async throws {
        let harness = try await Harness()
        harness.scratch.directory("tree"); harness.scratch.file("tree/leaf.txt", contents: "leaf")
        #expect(try await harness.send("COPY", "/tree", headers: ["Destination": harness.destination("/tree-copy"), "Depth": "infinity"]).status == 201)
        #expect(harness.scratch.contents("tree-copy/leaf.txt") == "leaf")
    }

    @Test
    func `DELETE removes a tree, and never the served root`() async throws {
        let harness = try await Harness()
        harness.scratch.directory("tree"); harness.scratch.file("tree/leaf.txt")
        #expect(try await harness.send("DELETE", "/tree").status == 204 && !harness.scratch.exists("tree"))
        #expect(try await harness.send("DELETE", "/tree").status == 404)
        #expect(try await harness.send("DELETE", "/").status == 403 && harness.scratch.exists(""))
    }

    @Test(arguments: ["未命名文件夹", "100% #? 😀", "%E6%9C%AA"])
    func `DELETE accepts encoded folder names and collection trailing slashes`(name: String) async throws {
        let harness = try await Harness(), container = ".Trash/BA394090-7848-4AC2-B6C1-F8035B8120BF"
        harness.scratch.directory(".Trash"); harness.scratch.directory(container)
        let relative = container + "/" + name, path = harness.scratch.directory(relative)
        harness.scratch.file(relative + "/内容.txt", contents: "remove")
        harness.scratch.file(container + "/保留.txt", contents: "keep")
        let target = RemotePath.href(for: path, root: harness.scratch.root, isCollection: true)

        let listing = try await harness.send("PROPFIND", "/" + container + "/", headers: ["Depth": "1"])
        #expect(listing.status == 207 && listing.text.contains("<D:href>" + target + "</D:href>"))
        #expect(try await harness.send("DELETE", target).status == 204 && !harness.scratch.exists(relative) && harness.scratch.contents(container + "/保留.txt") == "keep")
    }

    @Test
    func `DELETE is permanent even when the backend trash is unavailable`() async throws {
        let bootstrap = Scratch()
        bootstrap.file(FilaTrash.directoryName, contents: "unavailable")
        let harness = try await Harness(service: LocalService(bootstrapRoot: bootstrap.root))
        harness.scratch.directory("tree"); harness.scratch.file("tree/leaf.txt")
        #expect(try await harness.send("DELETE", "/tree/").status == 204 && !harness.scratch.exists("tree") && bootstrap.contents(FilaTrash.directoryName) == "unavailable")
    }

    @Test
    func `Lock-dependent clients receive an explicit refusal`() async throws {
        let harness = try await Harness()
        harness.scratch.file("locked.txt", contents: "original")
        for method in ["LOCK", "UNLOCK"] {
            let reply = try await harness.send(method, "/locked.txt")
            #expect(reply.status == 405 && reply.header("lock-token") == nil)
        }
        let properties = try await harness.send("PROPFIND", "/locked.txt", headers: ["Depth": "0"])
        #expect(properties.text.contains("<D:supportedlock/>") && !properties.text.contains("<D:lockentry>"))
        for method in ["PUT", "DELETE", "MOVE", "COPY"] {
            let reply = try await harness.send(
                method, "/locked.txt",
                headers: ["If": "(<opaquelocktoken:prior-session>)", "Destination": "/changed.txt"],
                body: method == "PUT" ? Data("replacement".utf8) : nil,
            )
            #expect(reply.status == 501 && harness.scratch.contents("locked.txt") == "original" && !harness.scratch.exists("changed.txt"))
        }
    }

    @Test
    func `An escaped traversal is refused at the door`() async throws {
        let harness = try await Harness()
        #expect(try await harness.send("GET", "/%2e%2e/%2e%2e/etc/passwd").status == 400)
        #expect(try await harness.send("GET", "/a%2Fb").status == 400)
    }

    @Test
    func `A symlink pointing out of the served root is refused`() async throws {
        let harness = try await Harness()
        #expect(symlink("/private/etc", harness.scratch.path("escape")) == 0)
        #expect(try await harness.send("GET", "/escape/hosts").status == 403)
        #expect(try await harness.send("PROPFIND", "/escape", headers: ["Depth": "1"]).status == 403)
        #expect(try await harness.send("PUT", "/escape/planted", body: Data("x".utf8)).status == 403)
        #expect(!FileManager.default.fileExists(atPath: "/private/etc/planted"))
    }

    @Test
    func `An unknown verb is refused with the list of the ones that work`() async throws {
        let harness = try await Harness()
        let reply = try await harness.send("PATCH", "/", body: Data("x".utf8))
        #expect(reply.status == 405 && reply.header("allow")?.contains("MKCOL") == true)
    }

    @Test
    func `A download lands the bytes, reports progress, and refuses a 404 page`() async throws {
        let harness = try await Harness(), contents = String(repeating: "payload-", count: 100_000)
        harness.scratch.file("payload.bin", contents: contents)
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("fila-download-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let reported = Reports()
        let file = try await URLDownload.fetch(try #require(URL(string: "http://fila:s3cret@127.0.0.1:\(harness.port)/payload.bin")), into: staging) { reported.note($0.received) }
        #expect(try String(decoding: Data(contentsOf: file), as: UTF8.self) == contents && reported.last == Int64(contents.utf8.count))
        let missing = try #require(URL(string: "http://fila:s3cret@127.0.0.1:\(harness.port)/not-here.bin"))
        await #expect(throws: URLDownload.Failure.httpStatus(404)) { try await URLDownload.fetch(missing, into: staging) { _ in } }

        let closed = try #require(URL(string: "http://127.0.0.1:1/x")), started = Date()
        let refusal = await #expect(throws: URLError.self) { try await URLDownload.fetch(closed, into: staging) { _ in } }
        #expect(refusal?.code == .cannotConnectToHost && Date().timeIntervalSince(started) < 10)
    }

    @Test
    func `Copied text yields a link only when it holds exactly one`() {
        #expect(URLDownload.link(in: " https://example.com/a.zip\n")?.absoluteString == "https://example.com/a.zip")
        #expect(URLDownload.link(in: "看看这个 https://example.com/a.zip 很好用")?.absoluteString == "https://example.com/a.zip")
        #expect(URLDownload.link(in: "example.com/a.zip")?.host == "example.com")
        #expect(URLDownload.link(in: "https://a.com/1 https://b.com/2") == nil)
        #expect(URLDownload.link(in: "ftp://example.com/a") == nil && URLDownload.link(in: "https://") == nil && URLDownload.link(in: "notes") == nil)
    }

    @Test
    func `A download's name comes from the URL, and cannot be a path`() throws {
        #expect(try URLDownload.suggestedName(for: #require(URL(string: "http://x/a/b.zip"))) == "b.zip")
        #expect(try URLDownload.suggestedName(for: #require(URL(string: "http://x/"))) == "download")
        #expect(try URLDownload.suggestedName(for: #require(URL(string: "http://x"))) == "download")
        #expect(URLDownload.sanitize("../../etc/passwd") == ".._.._etc_passwd")
        #expect(URLDownload.sanitize("..") == nil && URLDownload.sanitize("/") == nil && URLDownload.sanitize("  ") == nil)
    }

    @Test
    func `Connections and their verdicts reach the log the user reads`() async throws {
        let harness = try await Harness()
        _ = try await harness.send("OPTIONS", "/")
        for _ in 0 ..< 100 where !harness.server.log.contains(where: { $0.text.contains("OPTIONS / → 200") }) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let lines = harness.server.log.map(\.text)
        #expect(lines.contains { $0.contains("Sharing started on port ") } && lines.contains { $0.contains("connected") } && lines.contains { $0.contains("OPTIONS / → 200") })
    }
}
