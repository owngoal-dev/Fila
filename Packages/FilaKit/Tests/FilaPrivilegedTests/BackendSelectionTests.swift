import CRemoveFile
import Darwin
import FilaClient
@testable import FilaPrivileged
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Backend selection")
struct BackendSelectionTests {
    private func withLayout(withDaemon: Bool, _ body: (URL) -> Void) {
        let prefix = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("fila-install-\(UInt32.random(in: 0 ..< .max))", isDirectory: true)
        defer { removefile(prefix.path, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) }
        let bundle = prefix.appendingPathComponent("Applications/Fila.app", isDirectory: true)
        try? FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        if withDaemon {
            let libexec = prefix.appendingPathComponent("usr/libexec", isDirectory: true)
            try? FileManager.default.createDirectory(at: libexec, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: libexec.appendingPathComponent("filad").path, contents: Data())
        }
        body(bundle)
    }

    @Test
    func `A deb layout with the daemon beside the app is a daemon install`() {
        withLayout(withDaemon: true) { #expect(DaemonInstallation.isInstalled(besideBundleAt: $0)) }
    }

    @Test
    func `The same layout without the binary is not`() {
        withLayout(withDaemon: false) { #expect(!DaemonInstallation.isInstalled(besideBundleAt: $0)) }
    }

    @Test
    func `An app installed outside an Applications directory never is`() {
        #expect(!DaemonInstallation.isInstalled(besideBundleAt: URL(fileURLWithPath: "/private/var/containers/Bundle/Application/UUID/Fila.app")))
    }

    @Test
    func `A rootful layout resolves against the volume root`() {
        #expect(!DaemonInstallation.isInstalled(besideBundleAt: URL(fileURLWithPath: "/Applications/Fila.app")))
    }

    @Test
    func `A root-owned container mirror with a rootless daemon is a daemon install`() throws {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("fila-container-install-\(UInt32.random(in: 0 ..< .max))", isDirectory: true)
        defer { removefile(scratch.path, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) }

        let uuid = "A1B2C3D4-E5F6-4789-ABCD-0123456789EF"
        let containers = scratch.appendingPathComponent("containers", isDirectory: true)
        let bundle = containers.appendingPathComponent("\(uuid)/Fila.app", isDirectory: true)
        let executable = bundle.appendingPathComponent("Fila")
        let rootless = scratch.appendingPathComponent("jb", isDirectory: true)
        let libexec = rootless.appendingPathComponent("usr/libexec", isDirectory: true)
        let owner = getuid()

        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: executable.path, contents: Data("exec".utf8))
        #expect(chmod(executable.path, 0o755) == 0)

        // Without rootless filad, container mirror falls back to local.
        #expect(!DaemonInstallation.isInstalled(
            besideBundleAt: bundle,
            containerAppsRoot: containers.path,
            rootlessPrefix: rootless.path,
            trustedOwner: owner,
        ))

        // With rootless filad present and trusted owner, returns true.
        try FileManager.default.createDirectory(at: libexec, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: libexec.appendingPathComponent("filad").path, contents: Data())
        #expect(DaemonInstallation.isInstalled(
            besideBundleAt: bundle,
            containerAppsRoot: containers.path,
            rootlessPrefix: rootless.path,
            trustedOwner: owner,
        ))

        // Wrong owner (e.g. TrollStore uid 33/501 when trustedOwner is 0) returns false even when filad exists.
        #expect(!DaemonInstallation.isInstalled(
            besideBundleAt: bundle,
            containerAppsRoot: containers.path,
            rootlessPrefix: rootless.path,
            trustedOwner: owner &+ 1,
        ))

        // Group-writable, world-writable, and non-executable binaries are rejected.
        for badMode: mode_t in [0o775, 0o757, 0o644] {
            #expect(chmod(executable.path, badMode) == 0)
            #expect(!DaemonInstallation.isInstalled(
                besideBundleAt: bundle,
                containerAppsRoot: containers.path,
                rootlessPrefix: rootless.path,
                trustedOwner: owner,
            ))
        }
        #expect(chmod(executable.path, 0o755) == 0)

        // Invalid UUID and path traversal are rejected.
        let badUUIDBundle = containers.appendingPathComponent("not-a-uuid/Fila.app", isDirectory: true)
        try FileManager.default.createDirectory(at: badUUIDBundle, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: badUUIDBundle.appendingPathComponent("Fila").path, contents: Data("exec".utf8))
        #expect(chmod(badUUIDBundle.appendingPathComponent("Fila").path, 0o755) == 0)
        #expect(!DaemonInstallation.isInstalled(
            besideBundleAt: badUUIDBundle,
            containerAppsRoot: containers.path,
            rootlessPrefix: rootless.path,
            trustedOwner: owner,
        ))

        let traversalBundle = URL(fileURLWithPath: containers.path + "/\(uuid)/../\(uuid)/Fila.app", isDirectory: true)
        #expect(!DaemonInstallation.isInstalled(
            besideBundleAt: traversalBundle,
            containerAppsRoot: containers.path,
            rootlessPrefix: rootless.path,
            trustedOwner: owner,
        ))
    }

    @Test
    func `A missing daemon that is installed keeps throwing rather than falling back`() async {
        let link = DaemonLink(daemonIsInstalled: true)
        for _ in 0 ..< 8 {
            await #expect(throws: (any Error).self) { try await link.hello() }
        }
    }

    @Test
    func `Asking faster does not shorten the grace period`() async {
        let link = DaemonLink(daemonIsInstalled: false, grace: 60)
        for _ in 0 ..< 50 {
            await #expect(throws: (any Error).self) { try await link.hello() }
        }
    }

    @Test
    func `No daemon installed falls back in-process once the grace period is up, for good`() async throws {
        let link = DaemonLink(daemonIsInstalled: false, grace: 0)
        await #expect(throws: (any Error).self) { try await link.hello() }
        let hello = try await link.hello()
        #expect(hello.protocolVersion == FilaProtocol.version && !hello.isPrivileged && hello.installRoot.isEmpty)
        guard case .local = hello.backend else {
            Issue.record("expected the local backend, got \(hello.backend)")
            return
        }
        #expect(try await link.hello().backend == hello.backend)
    }

    @Test
    func `A fallen-back link lists and reports jobs through the streams it owned all along`() async throws {
        let link = DaemonLink(daemonIsInstalled: false, grace: 0)
        _ = try? await link.hello()
        _ = try await link.hello()

        let root = NSTemporaryDirectory() + "fila-fallback-\(UInt32.random(in: 0 ..< .max))"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { removefile(root, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) }
        try await link.create(.emptyFile, at: root + "/one")
        #expect(try await link.list(directory: root).entries.map(\.name) == ["one"])

        let identifier = try await link.startJob(JobRequest(kind: .delete, sources: [root + "/one"], useTrash: false))
        var completed = false
        for await update in link.jobEvents where update.identifier == identifier {
            if case .completed = update.event { completed = true; break }
        }
        #expect(completed)
        #expect(access(root + "/one", F_OK) != 0)
    }
}
