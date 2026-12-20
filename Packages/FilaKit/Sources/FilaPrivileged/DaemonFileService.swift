import FilaClient
import FilaLog
import FilaProtocol
import Foundation
import XPC

final class DaemonFileService: LocalFileAccess, @unchecked Sendable {
    private let queue = DispatchQueue(label: "wiki.qaq.fila.client", qos: .userInitiated)
    private let stateLock = NSLock()
    private var connection: xpc_connection_t?
    private var connectionGeneration: UInt64 = 0
    private var logInstance: String?
    private let streams: FileEventStreams

    var jobEvents: AsyncStream<JobUpdate> { streams.jobEvents }
    var searchResults: AsyncStream<SearchUpdate> { streams.searchResults }
    var onLinkLost: (@Sendable () -> Void)?

    init(streams: FileEventStreams) {
        self.streams = streams
    }

    // MARK: - Requests

    func hello() async throws -> LocalHello {
        let reply = try await send(.hello) { xpc_dictionary_set_uint64($0, FilaWireKey.version, FilaProtocol.version) }
        guard let root = xpc_dictionary_get_string(reply, FilaWireKey.installRoot) else {
            throw FilaFailure(code: .operationFailed)
        }
        return LocalHello(
            protocolVersion: xpc_dictionary_get_uint64(reply, FilaWireKey.version),
            backend: .daemon(installRoot: String(cString: root)),
        )
    }

    func closeDirectory(cursor: UInt64) async throws {
        _ = try await send(.closeDirectory) { xpc_dictionary_set_uint64($0, FilaWireKey.cursor, cursor) }
    }

    func list(directory: String, cursor: UInt64) async throws -> DirectoryPage {
        let reply = try await send(.listDirectory) {
            xpc_dictionary_set_string($0, FilaWireKey.path, directory)
            xpc_dictionary_set_uint64($0, FilaWireKey.cursor, cursor)
        }
        var entries: [FileNode] = []
        if let array = xpc_dictionary_get_array(reply, FilaWireKey.entries) {
            entries.reserveCapacity(xpc_array_get_count(array))
            for index in 0 ..< xpc_array_get_count(array) {
                if let node = FileNode(decoding: xpc_array_get_value(array, index)) { entries.append(node) }
            }
        }
        return DirectoryPage(entries: entries, cursor: xpc_dictionary_get_uint64(reply, FilaWireKey.cursor))
    }

    func details(of path: String) async throws -> FileDetails {
        let reply = try await send(.statPath) { xpc_dictionary_set_string($0, FilaWireKey.path, path) }
        guard let value = xpc_dictionary_get_value(reply, FilaWireKey.details),
              let details = FileDetails(decoding: value) else { throw FilaFailure(code: .operationFailed, path: path) }
        return details
    }

    func open(_ path: String, flags: Int32, mode: mode_t) async throws -> Int32 {
        let reply = try await send(.openPath) {
            xpc_dictionary_set_string($0, FilaWireKey.path, path)
            xpc_dictionary_set_int64($0, FilaWireKey.openFlags, Int64(flags))
            xpc_dictionary_set_uint64($0, FilaWireKey.mode, UInt64(mode))
        }
        let descriptor = xpc_dictionary_dup_fd(reply, FilaWireKey.descriptor)
        guard descriptor >= 0 else { throw FilaFailure(code: .operationFailed, path: path) }
        return descriptor
    }

    func create(_ template: NodeTemplate, at path: String, mode: mode_t?) async throws {
        _ = try await send(.createNode) {
            xpc_dictionary_set_string($0, FilaWireKey.path, path)
            template.encode(into: $0)
            if let mode { xpc_dictionary_set_uint64($0, FilaWireKey.mode, UInt64(mode)) }
        }
    }

    func rename(_ source: String, to destination: String, exclusive: Bool, overrideGuard: Bool) async throws {
        _ = try await send(.rename) {
            xpc_dictionary_set_string($0, FilaWireKey.path, source)
            xpc_dictionary_set_string($0, FilaWireKey.destination, destination)
            xpc_dictionary_set_bool($0, FilaWireKey.exclusive, exclusive)
            xpc_dictionary_set_bool($0, FilaWireKey.overrideGuard, overrideGuard)
        }
    }

    func remove(_ path: String, directory: Bool, overrideGuard: Bool) async throws {
        _ = try await send(.removeNode) {
            xpc_dictionary_set_string($0, FilaWireKey.path, path)
            xpc_dictionary_set_bool($0, FilaWireKey.removeDirectory, directory)
            xpc_dictionary_set_bool($0, FilaWireKey.overrideGuard, overrideGuard)
        }
    }

    func setAttributes(_ change: AttributeChange, at path: String) async throws -> AttributeOutcome {
        let reply = try await send(.setAttributes) {
            xpc_dictionary_set_string($0, FilaWireKey.path, path)
            xpc_dictionary_set_value($0, FilaWireKey.attributes, change.encoded())
        }
        return AttributeOutcome(unchangedSharedFiles: Int(clamping: xpc_dictionary_get_uint64(reply, FilaWireKey.unchangedSharedFiles)))
    }

    func replaceItem(at target: String, withTemporary temporary: String) async throws {
        _ = try await send(.replaceItem) {
            xpc_dictionary_set_string($0, FilaWireKey.path, temporary)
            xpc_dictionary_set_string($0, FilaWireKey.destination, target)
        }
    }

    func mountPoints() async throws -> [MountPoint] {
        let reply = try await send(.mountPoints) { _ in }
        guard let values = xpc_dictionary_get_value(reply, FilaWireKey.mounts),
              xpc_get_type(values) == FilaXPC.typeArray else { throw FilaFailure(code: .operationFailed) }
        return try (0 ..< xpc_array_get_count(values)).map { index in
            guard let mount = MountPoint(decoding: xpc_array_get_value(values, index)) else {
                throw FilaFailure(code: .operationFailed)
            }
            return mount
        }
    }

    func volumeInfo(for path: String) async throws -> VolumeInfo {
        let reply = try await send(.volumeInfo) { xpc_dictionary_set_string($0, FilaWireKey.path, path) }
        guard let value = xpc_dictionary_get_value(reply, FilaWireKey.volume),
              let info = VolumeInfo(decoding: value) else { throw FilaFailure(code: .operationFailed, path: path) }
        return info
    }

    func extendedAttribute(_ name: String, at path: String) async throws -> Data {
        let reply = try await send(.readExtendedAttribute) {
            xpc_dictionary_set_string($0, FilaWireKey.path, path)
            xpc_dictionary_set_string($0, FilaWireKey.attributeName, name)
        }
        // Distinguish a valid 0-byte xattr from an absent key (both return nil from xpc_dictionary_get_data).
        guard xpc_dictionary_get_value(reply, FilaWireKey.attributeValue) != nil else {
            throw FilaFailure(code: .operationFailed, path: path)
        }
        var length = 0
        guard let bytes = xpc_dictionary_get_data(reply, FilaWireKey.attributeValue, &length) else { return Data() }
        return Data(bytes: bytes, count: length)
    }

    func startJob(_ job: JobRequest) async throws -> UInt64 {
        let reply = try await send(.startJob) { job.encode(into: $0) }
        return xpc_dictionary_get_uint64(reply, FilaWireKey.jobIdentifier)
    }

    func cancelJob(_ identifier: UInt64) async throws {
        _ = try await send(.cancelJob) { xpc_dictionary_set_uint64($0, FilaWireKey.jobIdentifier, identifier) }
    }

    func listJobs() async throws -> [JobSnapshot] {
        let reply = try await send(.listJobs) { _ in }
        guard let array = xpc_dictionary_get_array(reply, FilaWireKey.jobs) else { return [] }
        var snapshots: [JobSnapshot] = []
        snapshots.reserveCapacity(xpc_array_get_count(array))
        for index in 0 ..< xpc_array_get_count(array) {
            if let snapshot = JobSnapshot(decoding: xpc_array_get_value(array, index)) {
                snapshots.append(snapshot)
            }
        }
        return snapshots
    }

    func setAppForeground(_ foreground: Bool) async throws {
        _ = try await send(.setAppForeground) {
            xpc_dictionary_set_bool($0, FilaWireKey.appForeground, foreground)
        }
    }

    func fetchLog(
        since sequence: UInt64,
        level: FilaLog.Level,
    ) async throws -> (records: [FilaLog.Record], dropped: UInt64) {
        let instance = locked { logInstance }
        let reply = try await send(.fetchLog) {
            FilaLog.Record.encodeRequest(since: sequence, level: level, instance: instance, into: $0)
        }
        let answer = FilaLog.Record.decodeReply(reply)
        if !answer.records.isEmpty || instance == nil {
            locked { logInstance = answer.instance }
        }
        return (answer.records, answer.dropped)
    }

    func invalidate() {
        let existing = locked {
            let current = connection
            connection = nil
            return current
        }
        if let existing { xpc_connection_cancel(existing) }
    }

    func invalidate(generation stale: UInt64) {
        let existing = locked { connectionGeneration == stale ? connection : nil }
        guard let existing else { return }
        // Notify before clearing `connection` so no replacement link can race ahead of the loss callback.
        onLinkLost?()
        let retires = locked {
            guard connectionGeneration == stale, connection === existing else { return false }
            connection = nil
            return true
        }
        if retires {
            xpc_connection_cancel(existing)
        }
    }

    var hasActiveConnection: Bool {
        locked { connection != nil }
    }

    func isNewest(_ generation: UInt64) -> Bool {
        locked { connectionGeneration == generation }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    // MARK: - Transport

    func send(_ operation: FilaOperation, fill: (xpc_object_t) -> Void) async throws -> xpc_object_t {
        let request = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(request, FilaWireKey.operation, operation.rawValue)
        fill(request)

        let logging = operation != .fetchLog
        if logging { FilaLog.verbose("→ \(operation.name) \(FilaLog.requestPath(request))") }

        let (connection, generation) = try activeConnection()
        let reply: xpc_object_t = try await withCheckedThrowingContinuation { continuation in
            xpc_connection_send_message_with_reply(connection, request, queue) { reply in
                if xpc_get_type(reply) == FilaXPC.typeDictionary {
                    continuation.resume(returning: reply)
                } else {
                    FilaLog.info("link reset during \(operation.name)")
                    self.invalidate(generation: generation)
                    continuation.resume(throwing: FilaFailure(code: .operationFailed, systemError: ECONNRESET))
                }
            }
        }
        if let failure = FilaFailure.decode(reply) {
            if logging { FilaLog.verbose("✗ \(operation.name) \(failure.code.name)") }
            throw failure
        }
        if logging { FilaLog.verbose("← \(operation.name) ok") }
        return reply
    }

    func activeConnection() throws -> (connection: xpc_connection_t, generation: UInt64) {
        try locked {
            if let connection { return (connection, connectionGeneration) }
            guard let created = FilaProtocol.serviceName.withCString({
                filaCreateMachServiceConnection($0, queue, FilaXPCFlag.client)
            }) else { throw FilaFailure(code: .operationFailed, systemError: ENOENT) }
            let generation = connectionGeneration &+ 1
            xpc_connection_set_event_handler(created) { [weak self] message in
                guard let self else { return }
                if let update = JobEvent.decode(message) {
                    streams.yield(JobUpdate(identifier: update.jobIdentifier, event: update.event))
                } else if let result = SearchBatch.decode(message) {
                    streams.yield(SearchUpdate(identifier: result.jobIdentifier, batch: result.batch))
                } else if message === FilaXPC.errorConnectionInterrupted || message === FilaXPC.errorConnectionInvalid {
                    if isNewest(generation) { onLinkLost?() }
                }
            }
            xpc_connection_activate(created)
            connection = created
            connectionGeneration = generation
            return (created, generation)
        }
    }

    deinit {
        if let connection { xpc_connection_cancel(connection) }
    }
}
