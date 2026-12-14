import Darwin
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Path normalisation")
struct NormalizeTests {
    @Test
    func `Collapses to an absolute, separator-clean path`() {
        #expect(FilaGuard.normalize("/") == "/")
        #expect(FilaGuard.normalize("") == "/")
        #expect(FilaGuard.normalize("/private//var/") == "/private/var")
        #expect(FilaGuard.normalize("/private/./var") == "/private/var")
        #expect(FilaGuard.normalize("/private/var/mobile/..") == "/private/var")
        #expect(FilaGuard.normalize("/../..") == "/")
        #expect(FilaGuard.normalize("private/var") == "/private/var")
    }

    @Test
    func `Ancestry is by component, not by string prefix`() {
        #expect(FilaGuard.isAncestor("/private", of: "/private/var"))
        #expect(!FilaGuard.isAncestor("/priv", of: "/private/var"))
        #expect(!FilaGuard.isAncestor("/private/var", of: "/private/var"))
        #expect(FilaGuard.isAncestor("/", of: "/usr"))
        #expect(!FilaGuard.isAncestor("/", of: "/"))
    }
}

@Suite("Destruction guard")
struct DestructionGuardTests {
    private let bootstrap = "/var/jb"
    private func isProtected(_ path: String) -> Bool { FilaGuard.isDestructionProtected(path, bootstrapRoot: bootstrap) }

    @Test
    func `Refuses the nodes that keep the device bootable`() {
        for path in ["/", "/private/var/mobile", "/private", "/System", bootstrap, bootstrap + "/usr"] {
            #expect(isProtected(path))
        }
    }

    @Test
    func `Leaves everything inside them editable — which is the point of the app`() {
        for path in ["/private/var/mobile/Media/DCIM", "/System/Library/CoreServices/SpringBoard.app", bootstrap + "/usr/bin/dpkg", "/private/var/mobile/Documents"] {
            #expect(!isProtected(path))
        }
    }

    @Test
    func `Traversal is not a way around the list`() {
        #expect(isProtected("/private/var/mobile/.."))
        #expect(isProtected("/private/var/mobile/Media/../.."))
    }

    @Test
    func `A rootful layout has no bootstrap root of its own`() {
        #expect(FilaGuard.isDestructionProtected("/usr", bootstrapRoot: ""))
    }
}

@Suite("Filesystem assumptions the guard depends on")
struct CanonicalPathTests {
    @Test
    func `/var and /etc resolve into /private`() {
        #expect(realpathString("/var") == "/private/var")
        #expect(realpathString("/etc") == "/private/etc")
    }

    @Test
    func `A symlink to a protected directory does not launder it`() throws {
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let link = scratch + "/looks-harmless"
        #expect(symlink("/usr", link) == 0, "symlink failed: \(String(cString: strerror(errno)))")
        #expect(!FilaGuard.isDestructionProtected(link, bootstrapRoot: "/var/jb"))
        #expect(FilaGuard.isDestructionProtected(realpathString(link) ?? link, bootstrapRoot: "/var/jb"))
    }
}

func makeScratchDirectory() throws -> String {
    var template = Array((NSTemporaryDirectory() + "fila-tests.XXXXXX").utf8CString)
    guard let made = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }) else {
        throw FilaFailure(code: .operationFailed, systemError: errno)
    }
    return String(cString: made)
}

func realpathString(_ path: String) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    return path.withCString { source in buffer.withUnsafeMutableBufferPointer { realpath(source, $0.baseAddress) } }.map { _ in String(cString: buffer) }
}
