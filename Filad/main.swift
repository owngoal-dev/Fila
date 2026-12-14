import Dispatch
import FilaFileOps
import FilaLog
import FilaProtocol
import Foundation

FileOperations.runTerminalSessionIfRequested()

autoreleasepool {
    do {
        FilaLog.start(.daemon)
        FilaLog.info("filad started, pid \(getpid()), uid \(getuid())")
        let server = DaemonServer()
        try server.start()
        withExtendedLifetime(server) { dispatchMain() }
    } catch {
        FilaLog.error("filad could not register \(FilaProtocol.serviceName)")
        exit(EXIT_FAILURE)
    }
}
