import Darwin
import FilaFileOps
import FilaProtocol
import Foundation

enum DaemonInstallation {
    /// Checks `<prefix>/usr/libexec/filad` beside `<prefix>/Applications/Fila.app`; non-ENOENT `access` errors assume present.
    /// Falls back for root-owned container mirrors under `<containerAppsRoot>/<UUID>/Fila.app` when the rootless daemon exists.
    static func isInstalled(
        besideBundleAt bundle: URL,
        containerAppsRoot: String = BundleMirrorVerifier.defaultContainerAppsRoot,
        rootlessPrefix: String = BootstrapLayout.rootlessPrefix,
        trustedOwner: uid_t = 0,
    ) -> Bool {
        let applications = bundle.deletingLastPathComponent()
        if applications.lastPathComponent == "Applications" {
            let daemon = applications.deletingLastPathComponent().appendingPathComponent("usr/libexec/filad")
            return daemonExists(at: daemon.path)
        }
        return isInstalledForContainerMirror(
            bundleAt: bundle,
            containerAppsRoot: containerAppsRoot,
            rootlessPrefix: rootlessPrefix,
            trustedOwner: trustedOwner,
        )
    }

    private static func isInstalledForContainerMirror(
        bundleAt bundle: URL,
        containerAppsRoot: String,
        rootlessPrefix: String,
        trustedOwner: uid_t,
    ) -> Bool {
        for clientPath in FilaProtocol.clientPaths {
            let executableName = FilaPath.name(of: clientPath)
            let bundleName = FilaPath.name(of: FilaPath.directory(of: clientPath))
            guard BundleMirrorVerifier.isContainerBundlePath(
                bundle.path,
                containerAppsRoot: containerAppsRoot,
                bundleName: bundleName,
            ), let resolvedBundle = try? FilaPath.resolve(bundle.path) else { continue }
            let executablePath = FilaPath.join(resolvedBundle, executableName)
            guard BundleMirrorVerifier.isTrustedExecutable(
                at: executablePath,
                trustedOwner: trustedOwner,
                followSymlinks: false,
            ) else { continue }
            let daemonPath = rootlessPrefix + "/usr/libexec/filad"
            return daemonExists(at: daemonPath)
        }
        return false
    }

    private static func daemonExists(at path: String) -> Bool {
        guard access(path, F_OK) != 0 else { return true }
        return errno != ENOENT && errno != ENOTDIR
    }
}
