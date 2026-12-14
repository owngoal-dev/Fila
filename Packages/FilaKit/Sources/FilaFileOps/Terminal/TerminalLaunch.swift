import CTerminalSession
import Darwin
import Dispatch
import FilaProtocol
import Foundation

public struct TerminalRequest: Sendable {
    public var executable: String?
    public var package: String?
    public var user: TerminalUser
    public var redirectsScriptInterpreter: Bool
    public var workingDirectory: String?
    public var columns: UInt16
    public var rows: UInt16

    public init(
        executable: String? = nil,
        package: String? = nil,
        user: TerminalUser = .root,
        redirectsScriptInterpreter: Bool = false,
        workingDirectory: String? = nil,
        columns: UInt16 = 80,
        rows: UInt16 = 24,
    ) {
        self.executable = executable
        self.package = package
        self.user = user
        self.redirectsScriptInterpreter = redirectsScriptInterpreter
        self.workingDirectory = workingDirectory
        self.columns = max(1, columns)
        self.rows = max(1, rows)
    }
}

public struct TerminalLaunch: Sendable {
    /// Caller owns this PTY master fd and must `close(2)` it.
    public let descriptor: Int32
    public let process: TerminalProcess
    public let executable: String
    public let launcher: String
    public let userIdentifier: uid_t
}

public extension FileOperations {
    static func runTerminalSessionIfRequested() {
        fila_terminal_session_if_requested(CommandLine.argc, CommandLine.unsafeArgv)
    }

    func openTerminal(_ request: TerminalRequest) throws -> TerminalLaunch {
        let layout = BootstrapLayout(installRoot: bootstrapRoot)
        let plan = try TerminalPlan(request: request, layout: layout)
        let holder = try FilaPath.resolve(layout.resolve(layout.bootstrapPath("/usr/libexec/filad")))
        return try TerminalSpawn.run(plan, sessionHolder: holder, columns: request.columns, rows: request.rows)
    }
}
