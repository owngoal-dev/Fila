import CRemoveFile
import Darwin
@testable import FilaFileOps
import Foundation
import Testing

@Suite("Bundle mirror verifier")
struct BundleMirrorVerifierTests {
    private static let sampleUUID = "A1B2C3D4-E5F6-4789-ABCD-0123456789EF"

    private struct Fixture {
        let root: String
        let installRoot: String
        let installedBundle: String
        let installedExecutable: String
        let containersRoot: String
        let owner: uid_t

        init() throws {
            let unique = "fila-mirror-\(UInt32.random(in: 0 ..< .max))"
            let rawRoot = (NSTemporaryDirectory() as NSString).appendingPathComponent(unique)
            try FileManager.default.createDirectory(atPath: rawRoot, withIntermediateDirectories: true)
            root = try FilaPath.resolve(rawRoot)
            installRoot = root + "/bootstrap"
            installedBundle = installRoot + "/Applications/Fila.app"
            installedExecutable = installedBundle + "/Fila"
            containersRoot = root + "/containers"
            owner = getuid()

            try createDirectory(installRoot + "/Applications", mode: 0o755)
            try createDirectory(containersRoot, mode: 0o755)
            try populateBundle(at: installedBundle)
        }

        func cleanup() {
            removefile(root, nil, removefile_flags_t(REMOVEFILE_RECURSIVE))
        }

        func makeVerifier(trustedOwner: uid_t? = nil, containerAppsRoot: String? = nil) -> BundleMirrorVerifier {
            BundleMirrorVerifier(
                installedClientPaths: [installedExecutable],
                containerAppsRoot: containerAppsRoot ?? containersRoot,
                trustedOwner: trustedOwner ?? owner,
            )
        }

        @discardableResult
        func makeContainerMirror(uuid: String = BundleMirrorVerifierTests.sampleUUID) throws -> (bundle: String, executable: String) {
            let uuidDir = containersRoot + "/" + uuid
            try createDirectory(uuidDir, mode: 0o755)
            let bundle = uuidDir + "/Fila.app"
            try populateBundle(at: bundle)
            return (bundle, bundle + "/Fila")
        }

        private func populateBundle(at bundle: String) throws {
            try createDirectory(bundle, mode: 0o755)
            try writeFile(bundle + "/Fila", data: Data(repeating: 0x4D, count: 150_000), mode: 0o755)
            try writeFile(bundle + "/Info.plist", data: Data("plist-v1".utf8), mode: 0o644)
            try writeFile(bundle + "/Empty.dat", data: Data(), mode: 0o644)

            let framework = bundle + "/Frameworks/Example.framework"
            try createDirectory(bundle + "/Frameworks", mode: 0o755)
            try createDirectory(framework, mode: 0o755)
            try createDirectory(framework + "/Versions/A", mode: 0o755)
            try writeFile(framework + "/Versions/A/Example", data: Data("framework-binary-v1".utf8), mode: 0o755)
            try makeSymlink(at: framework + "/Versions/Current", target: "A")
            try makeSymlink(at: framework + "/Example", target: "Versions/Current/Example")

            let plugIn = bundle + "/PlugIns/Action.appex"
            try createDirectory(bundle + "/PlugIns", mode: 0o755)
            try createDirectory(plugIn, mode: 0o755)
            try writeFile(plugIn + "/Info.plist", data: Data("plugin-plist".utf8), mode: 0o644)
        }

        func createDirectory(_ path: String, mode: mode_t) throws {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            guard chmod(path, mode) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }

        func writeFile(_ path: String, data: Data, mode: mode_t) throws {
            let parent = FilaPath.directory(of: path)
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: path, contents: data)
            guard chmod(path, mode) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }

        func makeSymlink(at path: String, target: String) throws {
            guard symlink(target, path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            _ = lchmod(path, 0o755)
        }
    }

    @Test
    func `Fast path accepts canonical installed executable without walking bundle`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let verifier = fixture.makeVerifier(containerAppsRoot: fixture.root + "/missing-containers")
        #expect(verifier.isTrustedClientExecutable(at: fixture.installedExecutable))
        #expect(verifier.hashedFileCount == 0)
        #expect(verifier.cacheHitCount == 0)
    }

    @Test
    func `Fast path rejects untrusted owner, non-executable, and group or world writable binaries`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let wrongOwnerVerifier = fixture.makeVerifier(trustedOwner: fixture.owner &+ 1)
        #expect(!wrongOwnerVerifier.isTrustedClientExecutable(at: fixture.installedExecutable))

        let verifier = fixture.makeVerifier()
        #expect(chmod(fixture.installedExecutable, 0o644) == 0)
        #expect(!verifier.isTrustedClientExecutable(at: fixture.installedExecutable))

        #expect(chmod(fixture.installedExecutable, 0o775) == 0)
        #expect(!verifier.isTrustedClientExecutable(at: fixture.installedExecutable))

        #expect(chmod(fixture.installedExecutable, 0o757) == 0)
        #expect(!verifier.isTrustedClientExecutable(at: fixture.installedExecutable))
    }

    @Test
    func `Valid container mirror succeeds and caches subsequent checks until modified`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror()
        let verifier = fixture.makeVerifier()

        // First call hashes every regular file in the bundle (Fila, Info.plist, Empty.dat, Example, plugin Info.plist).
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))
        let firstHashCount = verifier.hashedFileCount
        #expect(firstHashCount == 5)
        #expect(verifier.cacheHitCount == 0)

        // Second call with unchanged metadata hits the cache without re-hashing.
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))
        #expect(verifier.cacheHitCount == 1)
        #expect(verifier.hashedFileCount == firstHashCount)

        // Updating both sides identically invalidates the cache, re-hashes, and succeeds.
        try fixture.writeFile(fixture.installedBundle + "/Info.plist", data: Data("plist-v2".utf8), mode: 0o644)
        try fixture.writeFile(mirror.bundle + "/Info.plist", data: Data("plist-v2".utf8), mode: 0o644)
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))
        #expect(verifier.cacheHitCount == 1)
        #expect(verifier.hashedFileCount == firstHashCount * 2)
    }

    @Test
    func `Lowercase RFC 4122 UUID is also accepted`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror(uuid: Self.sampleUUID.lowercased())
        let verifier = fixture.makeVerifier()
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))
    }

    @Test
    func `Modified main executable is rejected even with identical size`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror()
        let verifier = fixture.makeVerifier()
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))

        // Flip a single byte in the middle of the 150 KiB binary (same size, triggers cache invalidation + SHA-256 mismatch).
        var tampered = Data(repeating: 0x4D, count: 150_000)
        tampered[100_000] = 0x4E
        try fixture.writeFile(mirror.executable, data: tampered, mode: 0o755)
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))

        // Different size is also rejected.
        try fixture.writeFile(mirror.executable, data: Data("shorter".utf8), mode: 0o755)
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
    }

    @Test
    func `Modified file under Frameworks is rejected`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror()
        let verifier = fixture.makeVerifier()
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))

        // Same-size substitution inside Frameworks/.
        let frameworkBinary = mirror.bundle + "/Frameworks/Example.framework/Versions/A/Example"
        try fixture.writeFile(frameworkBinary, data: Data("framework-binary-v2".utf8), mode: 0o755)
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
    }

    @Test
    func `Extra unexpected file or missing file inside container bundle is rejected`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror()
        let verifier = fixture.makeVerifier()
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))

        // Extra dylib dropped into Frameworks/.
        let injected = mirror.bundle + "/Frameworks/Injected.dylib"
        try fixture.writeFile(injected, data: Data("evil".utf8), mode: 0o755)
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))

        // Removing the extra file restores verification.
        try FileManager.default.removeItem(atPath: injected)
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))

        // Missing file inside container bundle is rejected.
        try FileManager.default.removeItem(atPath: mirror.bundle + "/PlugIns/Action.appex/Info.plist")
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
    }

    @Test
    func `Wrong owner or group or world writable mode on any entry is rejected`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror()

        // Wrong owner on container/installed side (simulates TrollStore uid 33 / 501 vs root uid 0).
        let wrongOwnerVerifier = fixture.makeVerifier(trustedOwner: fixture.owner &+ 1)
        #expect(!wrongOwnerVerifier.isTrustedClientExecutable(at: mirror.executable))

        let verifier = fixture.makeVerifier()
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))

        // Group-writable nested file.
        let nestedPlist = mirror.bundle + "/PlugIns/Action.appex/Info.plist"
        #expect(chmod(nestedPlist, 0o664) == 0)
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
        #expect(chmod(nestedPlist, 0o644) == 0)

        // World-writable nested directory.
        let frameworksDir = mirror.bundle + "/Frameworks"
        #expect(chmod(frameworksDir, 0o757) == 0)
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
        #expect(chmod(frameworksDir, 0o755) == 0)

        // Group-writable root `.app` bundle directory.
        #expect(chmod(mirror.bundle, 0o775) == 0)
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
        #expect(chmod(mirror.bundle, 0o755) == 0)

        // World-writable file on the installed side also rejects.
        let installedPlist = fixture.installedBundle + "/Info.plist"
        #expect(chmod(installedPlist, 0o646) == 0)
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
        #expect(chmod(installedPlist, 0o644) == 0)
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))
    }

    @Test
    func `Invalid UUID, wrong nesting, symlinks, and path traversal are rejected`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror()
        let verifier = fixture.makeVerifier()

        // Invalid UUID shapes.
        let badUUIDs = [
            "UUID",
            "A1B2C3D4-E5F6-4789-ABCD-0123456789E", // 35 chars
            "A1B2C3D4-E5F6-4789-ABCD-0123456789EFF", // 37 chars
            "A1B2C3D4-E5F6-4789-ABCD-0123456789EG", // non-hex 'G'
            "A1B2C3D4_E5F6_4789_ABCD_0123456789EF", // wrong separators
            "A1B2C3D4E5F6-4789-ABCD-0123456789EF-", // misplaced hyphen
        ]
        for bad in badUUIDs {
            #expect(!BundleMirrorVerifier.isRFC4122UUID(bad))
            let badMirror = try fixture.makeContainerMirror(uuid: bad)
            #expect(!verifier.isTrustedClientExecutable(at: badMirror.executable))
        }

        // Extra directory depth under container root.
        let nestedDir = fixture.containersRoot + "/" + Self.sampleUUID + "/Extra"
        try fixture.createDirectory(nestedDir, mode: 0o755)
        try FileManager.default.copyItem(atPath: fixture.installedBundle, toPath: nestedDir + "/Fila.app")
        #expect(!verifier.isTrustedClientExecutable(at: nestedDir + "/Fila.app/Fila"))

        // Path traversal pointing at either the valid mirror or the installed binary.
        let traversalToMirror = fixture.containersRoot + "/" + Self.sampleUUID + "/../" + Self.sampleUUID + "/Fila.app/Fila"
        #expect(!verifier.isTrustedClientExecutable(at: traversalToMirror))
        let traversalToInstalled = fixture.containersRoot + "/../bootstrap/Applications/Fila.app/Fila"
        #expect(!verifier.isTrustedClientExecutable(at: traversalToInstalled))
        let dotPath = fixture.containersRoot + "/./" + Self.sampleUUID + "/Fila.app/Fila"
        #expect(!verifier.isTrustedClientExecutable(at: dotPath))

        // Symlinked `.app` bundle pointing at installed bundle is rejected.
        let symlinkUUID = "11111111-2222-3333-4444-555555555555"
        try fixture.createDirectory(fixture.containersRoot + "/" + symlinkUUID, mode: 0o755)
        try fixture.makeSymlink(at: fixture.containersRoot + "/" + symlinkUUID + "/Fila.app", target: fixture.installedBundle)
        #expect(!verifier.isTrustedClientExecutable(at: fixture.containersRoot + "/" + symlinkUUID + "/Fila.app/Fila"))

        // Symlinked UUID container directory pointing at a valid UUID directory is rejected.
        let aliasUUID = "22222222-3333-4444-5555-666666666666"
        try fixture.makeSymlink(at: fixture.containersRoot + "/" + aliasUUID, target: fixture.containersRoot + "/" + Self.sampleUUID)
        #expect(!verifier.isTrustedClientExecutable(at: fixture.containersRoot + "/" + aliasUUID + "/Fila.app/Fila"))

        // Sanity: the genuine mirror still passes.
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))
    }

    @Test
    func `Unsafe symlinks, symlink target mismatch, and special files are rejected`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror()
        let verifier = fixture.makeVerifier()
        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))

        // Absolute symlink target on both sides is rejected.
        try fixture.makeSymlink(at: fixture.installedBundle + "/AbsLink", target: "/etc/hosts")
        try fixture.makeSymlink(at: mirror.bundle + "/AbsLink", target: "/etc/hosts")
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
        try FileManager.default.removeItem(atPath: fixture.installedBundle + "/AbsLink")
        try FileManager.default.removeItem(atPath: mirror.bundle + "/AbsLink")

        // Relative symlink escaping bundle via `..` on both sides is rejected.
        try fixture.makeSymlink(at: fixture.installedBundle + "/Frameworks/Escape", target: "../../outside")
        try fixture.makeSymlink(at: mirror.bundle + "/Frameworks/Escape", target: "../../outside")
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
        try FileManager.default.removeItem(atPath: fixture.installedBundle + "/Frameworks/Escape")
        try FileManager.default.removeItem(atPath: mirror.bundle + "/Frameworks/Escape")

        // Multi-hop symlink escape (`up -> ..`, `escape -> up/..`) on both sides is rejected.
        try fixture.makeSymlink(at: fixture.installedBundle + "/Frameworks/up", target: "..")
        try fixture.makeSymlink(at: mirror.bundle + "/Frameworks/up", target: "..")
        try fixture.makeSymlink(at: fixture.installedBundle + "/Frameworks/escape2", target: "up/..")
        try fixture.makeSymlink(at: mirror.bundle + "/Frameworks/escape2", target: "up/..")
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
        try FileManager.default.removeItem(atPath: fixture.installedBundle + "/Frameworks/escape2")
        try FileManager.default.removeItem(atPath: mirror.bundle + "/Frameworks/escape2")
        try FileManager.default.removeItem(atPath: fixture.installedBundle + "/Frameworks/up")
        try FileManager.default.removeItem(atPath: mirror.bundle + "/Frameworks/up")

        // Symlink target mismatch in container bundle is rejected.
        let containerSymlink = mirror.bundle + "/Frameworks/Example.framework/Versions/Current"
        try FileManager.default.removeItem(atPath: containerSymlink)
        try fixture.makeSymlink(at: containerSymlink, target: "./A")
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
        try FileManager.default.removeItem(atPath: containerSymlink)
        try fixture.makeSymlink(at: containerSymlink, target: "A")

        // Special file (FIFO) on both sides is rejected.
        let installedFifo = fixture.installedBundle + "/pipe"
        let containerFifo = mirror.bundle + "/pipe"
        #expect(mkfifo(installedFifo, 0o644) == 0)
        #expect(mkfifo(containerFifo, 0o644) == 0)
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
        unlink(installedFifo)
        unlink(containerFifo)

        #expect(verifier.isTrustedClientExecutable(at: mirror.executable))
    }

    @Test
    func `Missing installed bundle rejects container mirror`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror()
        removefile(fixture.installedBundle, nil, removefile_flags_t(REMOVEFILE_RECURSIVE))

        let verifier = fixture.makeVerifier()
        #expect(!verifier.isTrustedClientExecutable(at: mirror.executable))
    }

    @Test
    func `Concurrent mirror verification is thread-safe`() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        let mirror = try fixture.makeContainerMirror()
        let verifier = fixture.makeVerifier()

        await withTaskGroup(of: Bool.self) { group in
            for _ in 0 ..< 16 {
                group.addTask {
                    verifier.isTrustedClientExecutable(at: mirror.executable)
                }
            }
            for await result in group {
                #expect(result)
            }
        }
        #expect(verifier.cacheHitCount >= 1)
    }
}
