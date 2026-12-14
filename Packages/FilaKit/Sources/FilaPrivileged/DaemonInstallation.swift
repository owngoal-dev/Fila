import Darwin
import Foundation

enum DaemonInstallation {
    /// Checks `<prefix>/usr/libexec/filad` beside `<prefix>/Applications/Fila.app`; non-ENOENT `access` errors assume present.
    static func isInstalled(besideBundleAt bundle: URL) -> Bool {
        let applications = bundle.deletingLastPathComponent()
        guard applications.lastPathComponent == "Applications" else { return false }
        let daemon = applications.deletingLastPathComponent().appendingPathComponent("usr/libexec/filad")
        guard access(daemon.path, F_OK) != 0 else { return true }
        return errno != ENOENT && errno != ENOTDIR
    }
}
