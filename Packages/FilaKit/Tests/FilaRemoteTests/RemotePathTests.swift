@testable import FilaRemote
import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import Testing

@Suite("Request targets")
struct RemotePathTests {
    @Test
    func `Decodes after splitting, so an escaped separator stays inside a name`() {
        #expect(RemotePath.components(of: "/a/b%20c") == ["a", "b c"])
        #expect(RemotePath.components(of: "/a/%2e%2e/etc") == nil && RemotePath.components(of: "/a/b%2Fc") == nil)
    }

    @Test
    func `Refuses anything that could climb out`() {
        for bad in ["/../etc", "/a/../../etc", "/a/./b", "/a/%00b", "relative/path"] {
            #expect(RemotePath.components(of: bad) == nil)
        }
    }

    @Test
    func `A slash glued to a combining mark is still a slash`() {
        #expect(RemotePath.components(of: "/a/../\u{301}x") == nil)
        #expect(RemotePath.components(of: "/a/%2E%2E%2F%CC%81x") == nil)
        #expect(RemotePath.components(of: "/a/b%2F%CC%81c") == nil)
        #expect(RemotePath.components(of: "/a/\u{301}b") == ["a", "\u{301}b"])
    }

    @Test
    func `Stays under the served root`() {
        #expect(RemotePath.filesystemPath(for: "/", root: "/private/tmp/x") == "/private/tmp/x")
        #expect(RemotePath.filesystemPath(for: "/a/b", root: "/private/tmp/x") == "/private/tmp/x/a/b")
        #expect(RemotePath.filesystemPath(for: "/a/b", root: "/") == "/a/b")
        #expect(RemotePath.filesystemPath(for: "/../a", root: "/private/tmp/x") == nil)
    }

    @Test
    func `Takes the path out of the absolute form a Destination header uses`() {
        #expect(RemotePath.filesystemPath(for: "http://phone.local:8080/a/b", root: "/") == "/a/b")
        #expect(RemotePath.filesystemPath(for: "http://phone.local:8080", root: "/") == "/")
        #expect(RemotePath.filesystemPath(for: "http://phone.local/a?v=1", root: "/") == "/a")
    }

    @Test
    func `A URL in the query is not the target's scheme`() {
        #expect(RemotePath.components(of: "/keep.txt?ref=http://h/victim.txt") == ["keep.txt"])
        #expect(RemotePath.components(of: "/dir?x=http://h") == ["dir"])
        #expect(RemotePath.components(of: "/a#http://h/b") == ["a"])
        #expect(RemotePath.components(of: "/a/http://h/b") == ["a", "http:", "h", "b"])
        #expect(RemotePath.components(of: "http://h?x=/y") == [])
    }

    @Test
    func `Encodes an href a component at a time, separators included`() {
        #expect(RemotePath.href(for: "/a/b c", root: "/", isCollection: false) == "/a/b%20c")
        #expect(RemotePath.href(for: "/a/b", root: "/", isCollection: true) == "/a/b/")
        #expect(RemotePath.href(for: "/", root: "/", isCollection: true) == "/")
        #expect(RemotePath.href(for: "/tmp/x/a", root: "/tmp/x", isCollection: false) == "/a")
        #expect(RemotePath.escape("a&b?c#d") == "a%26b%3Fc%23d")
    }

    @Test
    func `An href the server publishes reads back as the path it was made from`() {
        for (path, root) in [("/r/\u{301}x", "/r"), ("/r/d/\u{301}x/y", "/r"), ("/\u{301}x", "/")] {
            let href = RemotePath.href(for: path, root: root, isCollection: false)
            #expect(!href.contains("%2F") && RemotePath.filesystemPath(for: href, root: root) == path)
        }
        #expect(RemotePath.components(of: "http://h/\u{301}x/y") == ["\u{301}x", "y"])
    }
}

@Suite("HTTP framing")
struct HTTPMessageTests {
    @Test
    func `Header names are case-insensitive, values keep their spelling`() {
        let request = HTTPRequest.parse(Data("PROPFIND /a HTTP/1.1\r\nHost: x\r\nDepth: 1\r\nCONTENT-LENGTH: 12\r\n".utf8))
        #expect(request?.method == "PROPFIND" && request?.target == "/a" && request?.depth == "1" && request?.contentLength == 12 && request?.wantsKeepAlive == true)
    }

    @Test
    func `An absent Depth means infinity, which is the one PROPFIND refuses`() {
        #expect(HTTPRequest.parse(Data("PROPFIND / HTTP/1.1\r\nHost: x\r\n".utf8))?.depth == "infinity")
    }

    @Test
    func `Overwrite is only false when it says F`() {
        #expect(HTTPRequest.parse(Data("MOVE /a HTTP/1.1\r\nOverwrite: F\r\n".utf8))?.allowsOverwrite == false)
        #expect(HTTPRequest.parse(Data("MOVE /a HTTP/1.1\r\nOverwrite: T\r\n".utf8))?.allowsOverwrite == true)
        #expect(HTTPRequest.parse(Data("MOVE /a HTTP/1.1\r\nHost: x\r\n".utf8))?.allowsOverwrite == true)
    }

    @Test
    func `Ranges, in the three forms a client sends`() {
        func range(_ text: String?, size: Int64 = 100) -> ByteRange.Parsed { ByteRange.parse(text, fileSize: size) }
        for (header, expectedOffset, expectedCount) in [("bytes=0-9", Int64(0), Int64(10)), ("bytes=90-", 90, 10), ("bytes=-10", 90, 10), ("bytes=95-200", 95, 5)] {
            if case let .range(value) = range(header) { #expect(value.offset == expectedOffset && value.count == expectedCount) }
            else { Issue.record("\(header) should parse") }
        }
        if case .unsatisfiable = range("bytes=200-") {} else { Issue.record("bytes=200- is unsatisfiable") }
        if case .absent = range(nil) {} else { Issue.record("no header means no range") }
        if case .absent = range("bytes=0-9,20-29") {} else { Issue.record("multiple ranges fall back") }
    }
}

@Suite("Authentication")
struct AuthenticationTests {
    private let nonces = DigestNonces()

    private func accepts(_ authorization: String?, method: String = "GET", target: String = "/", user: String = "fila", password: String = "s3cret") -> Bool {
        HTTPAuthentication.isAuthorized(request(authorization, method: method, target: target), username: user, password: password, nonces: nonces)
    }

    private func request(_ authorization: String?, method: String = "GET", target: String = "/") -> HTTPRequest {
        HTTPRequest.parse(Data(("\(method) \(target) HTTP/1.1\r\nHost: x\r\n" + (authorization.map { "Authorization: \($0)\r\n" } ?? "")).utf8))!
    }

    private func digest(user: String, password: String, method: String, uri: String, nonce: String, realm: String = HTTPAuthentication.realm) -> String {
        let ha1 = HTTPAuthentication.md5("\(user):\(realm):\(password)"), ha2 = HTTPAuthentication.md5("\(method):\(uri)")
        let response = HTTPAuthentication.md5("\(ha1):\(nonce):00000001:abc123:auth:\(ha2)")
        return #"Digest username="\#(user)", realm="\#(realm)", nonce="\#(nonce)", uri="\#(uri)", qop=auth, nc=00000001, cnonce="abc123", response="\#(response)", algorithm=MD5"#
    }

    @Test
    func `Only the right Basic credentials get in`() {
        let good = Data("fila:s3cret".utf8).base64EncodedString()
        #expect(accepts("Basic \(good)") && accepts("basic \(good)") && !accepts(nil))
        #expect(!accepts("Basic \(Data("fila:wrong".utf8).base64EncodedString())"))
        #expect(!accepts("Basic \(Data("other:s3cret".utf8).base64EncodedString())"))
        #expect(!accepts("Basic not-base64!!"))
        #expect(accepts("Basic \(Data("a:b:c".utf8).base64EncodedString())", user: "a", password: "b:c"))
    }

    @Test
    func `Digest is accepted, and is bound to the method and the path`() {
        let nonce = nonces.issue()
        #expect(accepts(digest(user: "fila", password: "s3cret", method: "GET", uri: "/", nonce: nonce)))
        #expect(!accepts(digest(user: "fila", password: "wrong", method: "GET", uri: "/", nonce: nonce)))
        #expect(!accepts(digest(user: "fila", password: "s3cret", method: "GET", uri: "/", nonce: nonce), method: "DELETE"))
        #expect(!accepts(digest(user: "fila", password: "s3cret", method: "GET", uri: "/", nonce: "made-up")))
        #expect(!accepts(digest(user: "fila", password: "s3cret", method: "GET", uri: "/", nonce: nonce), target: "/somewhere/else"))
        #expect(accepts(digest(user: "fila", password: "s3cret", method: "GET", uri: "/a/b", nonce: nonce), target: "/a/b"))
        #expect(accepts(digest(user: "fila", password: "s3cret", method: "GET", uri: "http://host:8080/a/b", nonce: nonce), target: "/a/b"))
        #expect(accepts(digest(user: "fila", password: "s3cret", method: "GET", uri: "/%2e%2e/etc", nonce: nonce), target: "/%2e%2e/etc"))
        #expect(!accepts(digest(user: "fila", password: "s3cret", method: "GET", uri: "/", nonce: nonce, realm: "Other")))
    }

    @Test
    func `Header parsing keeps commas inside quoted values`() {
        let fields = HTTPAuthentication.parse(#"Digest username="a,b", realm="Fila", nc=00000001, response="deadbeef""#)
        #expect(fields["username"] == "a,b" && fields["realm"] == "Fila" && fields["nc"] == "00000001" && fields["response"] == "deadbeef")
    }

    @Test
    func `A 401 offers Digest before Basic, and offers nothing else`() {
        let offered = HTTPAuthentication.challenges(nonces: nonces)
        #expect(offered.count == 2 && offered[0].hasPrefix("Digest ") && offered[1].hasPrefix("Basic ") && offered[0].contains("qop=\"auth\""))
    }

    @Test
    func `Only a nonce the server no longer knows is called stale`() {
        let wrong = request(digest(user: "fila", password: "wrong", method: "GET", uri: "/", nonce: nonces.issue()))
        #expect(!HTTPAuthentication.challenges(nonces: nonces, for: wrong)[0].contains("stale=true"))
        let forgotten = request(digest(user: "fila", password: "s3cret", method: "GET", uri: "/", nonce: "expired"))
        #expect(HTTPAuthentication.challenges(nonces: nonces, for: forgotten)[0].contains("stale=true"))
        #expect(!HTTPAuthentication.challenges(nonces: nonces, for: request(nil))[0].contains("stale=true"))
    }

    @Test
    func `A server with no password refuses to start`() {
        #expect(throws: WebDAVServer.StartFailure.passwordRequired) {
            try WebDAVServer(service: LocalService()).start(.init(port: 0, username: "fila", password: "", advertisesBonjour: false))
        }
    }
}

@Suite("XML")
struct DAVXMLTests {
    @Test
    func `A file named with markup does not break the listing`() {
        #expect(DAVXML.escape("a & b") == "a &amp; b" && DAVXML.escape("<x>") == "&lt;x&gt;" && DAVXML.escape("\"'") == "&quot;&apos;")
    }
}

private extension HTTPRequest {
    static func parse(_ block: Data) -> HTTPRequest? {
        let channel = EmbeddedChannel(handler: ByteToMessageHandler(HTTPRequestDecoder()))
        defer { _ = try? channel.finish() }
        do {
            _ = try channel.writeInbound(ByteBuffer(bytes: block + Data("\r\n".utf8)))
            while let part = try channel.readInbound(as: HTTPServerRequestPart.self) {
                if case let .head(head) = part { return HTTPRequest(head) }
            }
        } catch { return nil }
        return nil
    }
}
