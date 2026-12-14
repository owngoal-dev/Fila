import Darwin
import FilaLog
import Foundation

enum InstallRoot {
    static let current: String = {
        let suffix = "/usr/libexec/filad"
        guard let path = filaProcessPath(pid: getpid()), path.hasSuffix(suffix) else {
            // Never fall back to an empty rootful prefix on an unknown layout.
            FilaLog.error("filad could not determine its install root")
            exit(EXIT_FAILURE)
        }
        return String(path.dropLast(suffix.count))
    }()
}
