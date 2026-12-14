import FilaProtocol
import Foundation

public struct TerminalIdentifier: Sendable {
    public let value: UInt64
    public let owner: String?

    public init(value: UInt64, owner: String?) {
        self.value = value
        self.owner = owner
    }
}

public struct Terminal: Sendable {
    public let identifier: TerminalIdentifier
    /// Caller owns this PTY master fd and must `close(2)` it.
    public let descriptor: Int32
    public let executable: String
    public let userIdentifier: UInt32

    public init(identifier: TerminalIdentifier, descriptor: Int32, executable: String, userIdentifier: UInt32) {
        self.identifier = identifier
        self.descriptor = descriptor
        self.executable = executable
        self.userIdentifier = userIdentifier
    }

    public var isRoot: Bool { userIdentifier == 0 }
}

public protocol TerminalAccess: AnyObject, Sendable {
    func openTerminal(
        executable: String?,
        package: String?,
        user: TerminalUser,
        redirectsScriptInterpreter: Bool,
        workingDirectory: String?,
        columns: UInt16,
        rows: UInt16,
    ) async throws -> Terminal

    @discardableResult
    func closeTerminal(_ identifier: TerminalIdentifier) async throws -> Bool

    func invalidate()
}

public extension TerminalAccess {
    func openTerminal(
        executable: String? = nil,
        package: String? = nil,
        user: TerminalUser,
        redirectsScriptInterpreter: Bool = false,
        workingDirectory: String? = nil,
        columns: UInt16,
        rows: UInt16,
    ) async throws -> Terminal {
        try await openTerminal(
            executable: executable,
            package: package,
            user: user,
            redirectsScriptInterpreter: redirectsScriptInterpreter,
            workingDirectory: workingDirectory,
            columns: columns,
            rows: rows,
        )
    }
}

public protocol PrivilegedFileAccess: LocalFileAccess, TerminalAccess {}
