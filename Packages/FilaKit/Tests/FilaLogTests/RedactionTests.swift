@testable import FilaLog
import Foundation
import Testing

@Suite("Redaction")
struct RedactionTests {
    private let placeholder = FilaLog.redactedPlaceholder

    @Test
    func `Leaves an ordinary line exactly as it was`() {
        for line in [
            "stat /private/var/db/dslocal refused errno 13 Permission denied",
            "→ list /private/var/mobile/Library/Preferences",
            "job 4 copy 2 source(s) → /private/var/mobile/Documents",
            "guard refused /private/var/mobile",
            "peer accepted pid 4213",
        ] {
            #expect(FilaLog.redacting(line) == line)
        }
    }

    @Test
    func `An Authorization header loses its whole value`() {
        #expect(FilaLog.redacting("PROPFIND / Authorization: Basic Ym9iOmh1bnRlcjI=") == "PROPFIND / Authorization: \(placeholder)")
        #expect(FilaLog.redacting("authorization: Bearer eyJhbGciOi").hasSuffix(placeholder))
        #expect(!FilaLog.redacting("Authorization: Basic Ym9iOmh1bnRlcjI=").contains("Ym9i"))
    }

    @Test
    func `A bare auth scheme takes the token after it`() {
        #expect(FilaLog.redacting("sent Basic Ym9iOnB3") == "sent Basic \(placeholder)")
        #expect(FilaLog.redacting("sent Bearer eyJhbGciOi") == "sent Bearer \(placeholder)")
    }

    @Test
    func `A URL keeps its user and loses its password`() {
        #expect(FilaLog.redacting("mount https://bob:hunter2@dav.example.com/share") == "mount https://bob:\(placeholder)@dav.example.com/share")
        #expect(FilaLog.redacting("bob:hunter2@host") == "bob:\(placeholder)@host")
        #expect(FilaLog.redacting("listening on 0.0.0.0:8080") == "listening on 0.0.0.0:8080")
        #expect(FilaLog.redacting("peer bob@host") == "peer bob@host")
    }

    @Test
    func `An assignment whose key names a secret loses its value`() {
        #expect(FilaLog.redacting("GET /dav?password=hunter2") == "GET /dav?password=\(placeholder)")
        #expect(FilaLog.redacting("db_password=hunter2") == "db_password=\(placeholder)")
        #expect(FilaLog.redacting("token:hunter2") == "token:\(placeholder)")
        #expect(FilaLog.redacting("X-Auth-Token:abc123") == "X-Auth-Token:\(placeholder)")
        #expect(FilaLog.redacting("errno=13") == "errno=13" && FilaLog.redacting("mode=0644 uid=501") == "mode=0644 uid=501")
    }

    @Test
    func `A header written with a space after its colon loses the value after it`() {
        #expect(FilaLog.redacting("X-Auth-Token: abc123") == "X-Auth-Token: \(placeholder)")
        #expect(FilaLog.redacting("password: hunter2 then") == "password: \(placeholder) then")
        #expect(FilaLog.redacting("authorization:Basic dXNlcjpwdw==") == "authorization:\(placeholder)")
        #expect(!FilaLog.redacting("Cookie: sid=abc").contains("abc") && !FilaLog.redacting("Set-Cookie: sid=abc; HttpOnly").contains("abc"))
        #expect(FilaLog.redacting("errno: 13") == "errno: 13")
    }

    @Test
    func `A credential later in a query loses its value`() {
        #expect(FilaLog.redacting("GET /f?x=1&token=SECRET") == "GET /f?x=1&token=\(placeholder)")
        #expect(!FilaLog.redacting("GET /a?x=1&password=pw&y=2").contains("pw"))
        #expect(!FilaLog.redacting("GET /a?password=a&b").contains("&b"))
        #expect(FilaLog.redacting("GET /f?x=1&y=2") == "GET /f?x=1&y=2")
    }

    @Test
    func `A spawned command's password flag takes the argument after it`() {
        #expect(FilaLog.redacting("spawn /usr/bin/mount_webdav --password hunter2 /mnt") == "spawn /usr/bin/mount_webdav --password \(placeholder) /mnt")
        #expect(FilaLog.redacting("run tool -p hunter2") == "run tool -p \(placeholder)")
        let spaced = FilaLog.redacting("run tool -p   hunter2")
        #expect(spaced.contains(placeholder) && !spaced.contains("hunter2"))
    }

    @Test
    func `Truncation cannot resurrect a secret by cutting the scrubber short`() {
        let padding = String(repeating: "a", count: FilaLogRing.maximumMessageByteCount)
        #expect(!FilaLog.redacting("\(padding) password=hunter2").contains("hunter2"))
    }
}
