import FilaClient
import FilaLog
import FilaProtocol
import Foundation

public final class DaemonLink: PrivilegedFileAccess, @unchecked Sendable {
    private static let graceBeforeFallback: TimeInterval = 2.5

    private let streams: FileEventStreams
    private let daemon: DaemonFileService
    private let daemonIsInstalled: Bool
    private let stateLock = NSLock()
    private var bound: (any LocalFileAccess)?
    private var firstMiss: Date?
    private let grace: TimeInterval

    public var jobEvents: AsyncStream<JobUpdate> { streams.jobEvents }
    public var searchResults: AsyncStream<SearchUpdate> { streams.searchResults }

    public var onLinkLost: (@Sendable () -> Void)? {
        get { daemon.onLinkLost }
        set { daemon.onLinkLost = newValue }
    }

    public convenience init() {
        self.init(daemonIsInstalled: DaemonInstallation.isInstalled(besideBundleAt: Bundle.main.bundleURL))
    }

    init(daemonIsInstalled: Bool, grace: TimeInterval = DaemonLink.graceBeforeFallback) {
        self.grace = grace
        streams = FileEventStreams()
        self.daemonIsInstalled = daemonIsInstalled
        daemon = DaemonFileService(streams: streams)
    }

    /// Chooses daemon vs in-process once: if `filad` is installed beside the bundle, never demote;
    /// otherwise fall back to `LocalFileService` once `grace` has elapsed since the first miss.
    public func hello() async throws -> LocalHello {
        if let bound = current() { return try await bound.hello() }
        do {
            let hello = try await daemon.hello()
            bind(daemon)
            return hello
        } catch {
            guard !daemonIsInstalled, graceHasElapsed() else { throw error }
            return try await bind(LocalFileService(streams: streams)).hello()
        }
    }

    private func graceHasElapsed() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let first = firstMiss else {
            firstMiss = Date()
            return false
        }
        return Date().timeIntervalSince(first) >= grace
    }

    private func service() -> any LocalFileAccess { current() ?? daemon }

    private func current() -> (any LocalFileAccess)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return bound
    }

    @discardableResult
    private func bind(_ service: any LocalFileAccess) -> any LocalFileAccess {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let bound { return bound }
        bound = service
        return service
    }

    // MARK: - Requests

    public func closeDirectory(cursor: UInt64) async throws { try await service().closeDirectory(cursor: cursor) }
    public func list(directory: String, cursor: UInt64) async throws -> DirectoryPage { try await service().list(directory: directory, cursor: cursor) }
    public func details(of path: String) async throws -> FileDetails { try await service().details(of: path) }
    public func open(_ path: String, flags: Int32, mode: mode_t) async throws -> Int32 { try await service().open(path, flags: flags, mode: mode) }
    public func create(_ template: NodeTemplate, at path: String, mode: mode_t?) async throws { try await service().create(template, at: path, mode: mode) }

    public func rename(_ source: String, to destination: String, exclusive: Bool, overrideGuard: Bool) async throws {
        try await service().rename(source, to: destination, exclusive: exclusive, overrideGuard: overrideGuard)
    }

    public func remove(_ path: String, directory: Bool, overrideGuard: Bool) async throws {
        try await service().remove(path, directory: directory, overrideGuard: overrideGuard)
    }

    @discardableResult
    public func setAttributes(_ change: AttributeChange, at path: String) async throws -> AttributeOutcome {
        try await service().setAttributes(change, at: path)
    }

    public func replaceItem(at target: String, withTemporary temporary: String) async throws {
        try await service().replaceItem(at: target, withTemporary: temporary)
    }

    public func mountPoints() async throws -> [MountPoint] { try await service().mountPoints() }
    public func volumeInfo(for path: String) async throws -> VolumeInfo { try await service().volumeInfo(for: path) }
    public func extendedAttribute(_ name: String, at path: String) async throws -> Data { try await service().extendedAttribute(name, at: path) }
    public func startJob(_ job: JobRequest) async throws -> UInt64 { try await service().startJob(job) }
    public func cancelJob(_ identifier: UInt64) async throws { try await service().cancelJob(identifier) }
    public func listJobs() async throws -> [JobSnapshot] { try await service().listJobs() }

    public func setAppForeground(_ foreground: Bool) async throws {
        if let bound = current() {
            if bound === daemon, !daemon.hasActiveConnection {
                return
            }
            try await bound.setAppForeground(foreground)
            return
        }
        guard daemon.hasActiveConnection else { return }
        try await daemon.setAppForeground(foreground)
    }

    public func openTerminal(
        executable: String?,
        package: String?,
        user: TerminalUser,
        redirectsScriptInterpreter: Bool,
        workingDirectory: String?,
        columns: UInt16,
        rows: UInt16,
    ) async throws -> Terminal {
        guard try await hello().isPrivileged else {
            throw FilaFailure(code: .notPermitted, path: executable ?? package)
        }
        let reply = try await daemon.send(.openTerminal) { request in
            if let executable { xpc_dictionary_set_string(request, FilaWireKey.path, executable) }
            if let package { xpc_dictionary_set_string(request, FilaWireKey.package, package) }
            if let workingDirectory { xpc_dictionary_set_string(request, FilaWireKey.workingDirectory, workingDirectory) }
            xpc_dictionary_set_int64(request, FilaWireKey.terminalUser, user.rawValue)
            xpc_dictionary_set_bool(request, FilaWireKey.redirectsScriptInterpreter, redirectsScriptInterpreter)
            xpc_dictionary_set_uint64(request, FilaWireKey.columns, UInt64(columns))
            xpc_dictionary_set_uint64(request, FilaWireKey.rows, UInt64(rows))
        }
        let identifier = TerminalIdentifier(
            value: xpc_dictionary_get_uint64(reply, FilaWireKey.terminalIdentifier),
            owner: xpc_dictionary_get_string(reply, FilaWireKey.terminalOwner).map { String(cString: $0) },
        )
        let descriptor = xpc_dictionary_dup_fd(reply, FilaWireKey.descriptor)
        guard descriptor >= 0, identifier.value != 0,
              let program = xpc_dictionary_get_string(reply, FilaWireKey.path),
              let user = xpc_dictionary_get_value(reply, FilaWireKey.userIdentifier),
              xpc_get_type(user) == FilaXPC.typeUInt64,
              let userIdentifier = UInt32(exactly: xpc_uint64_get_value(user))
        else {
            if descriptor >= 0 { close(descriptor) }
            if identifier.value != 0 { _ = try? await closeTerminal(identifier) }
            throw FilaFailure(code: .operationFailed, path: executable ?? package)
        }
        return Terminal(
            identifier: identifier,
            descriptor: descriptor,
            executable: String(cString: program),
            userIdentifier: userIdentifier,
        )
    }

    @discardableResult
    public func closeTerminal(_ identifier: TerminalIdentifier) async throws -> Bool {
        let reply = try await daemon.send(.closeTerminal) { request in
            xpc_dictionary_set_uint64(request, FilaWireKey.terminalIdentifier, identifier.value)
            if let owner = identifier.owner { xpc_dictionary_set_string(request, FilaWireKey.terminalOwner, owner) }
        }
        return identifier.owner != nil && xpc_dictionary_get_bool(reply, FilaWireKey.terminalExited)
    }

    public func fetchLog(
        since sequence: UInt64,
        level: FilaLog.Level,
    ) async throws -> (records: [FilaLog.Record], dropped: UInt64) {
        try await service().fetchLog(since: sequence, level: level)
    }

    public func invalidate() { daemon.invalidate() }

    deinit { streams.finish() }
}
