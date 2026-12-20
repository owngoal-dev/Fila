import Darwin
import Dispatch
import FilaFileOps
import FilaLog
import FilaProtocol
import Foundation
import XPC

/// On-demand Mach service listener and XPC dispatcher over `FilaFileOps`.
/// All mutable state is isolated to `controlQueue`.
final class DaemonServer: @unchecked Sendable {
    private static let idleExitDelay: DispatchTimeInterval = .seconds(3)

    private final class Peer {
        let connection: xpc_connection_t
        var key: ObjectIdentifier { ObjectIdentifier(connection as AnyObject) }
        let listings = ListingRegistry()
        var jobs: [UInt64: FileJob] = [:]
        var terminals: [UInt64: TerminalProcess] = [:]
        let terminalOwner = UUID().uuidString
        var isForeground = true

        init(connection: xpc_connection_t) { self.connection = connection }
    }

    private let controlQueue = DispatchQueue(label: "wiki.qaq.fila.daemon.control", qos: .utility, autoreleaseFrequency: .workItem)
    // Separate serial lanes prevent thread growth under launchd's 6 MB jetsam cap
    // while keeping long searches/archives from blocking file jobs.
    private let jobQueue = DispatchQueue(label: "wiki.qaq.fila.daemon.jobs", qos: .utility)
    private let searchQueue = DispatchQueue(label: "wiki.qaq.fila.daemon.search", qos: .userInitiated)
    private let archiveQueue = DispatchQueue(label: "wiki.qaq.fila.daemon.archive", qos: .utility)
    private let authenticator = PeerAuthenticator()
    private let operations = FileOperations(
        bootstrapRoot: InstallRoot.current,
        archiveHelper: InstallRoot.current + "/usr/libexec/fila-archive",
    )
    private let jobStore = DaemonJobStore()

    private var listener: xpc_connection_t?
    private var terminationSources: [DispatchSourceSignal] = []
    private var peers: [ObjectIdentifier: Peer] = [:]
    private var persistentJobs: [UInt64: PersistentJob] = [:]
    private var completedJobs: [JobSnapshot] = []
    private var idleGeneration: UInt64 = 0
    private var nextJobIdentifier: UInt64 = 1
    private var nextTerminalIdentifier: UInt64 = 1
    private var runningJobCount = 0
    private var liveTerminalCount = 0
    private var pendingNotifications = 0

    func start() throws {
        try controlQueue.sync { try startOnControlQueue() }
    }

    private func startOnControlQueue() throws {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard listener == nil else { return }
        completedJobs = jobStore.load()
        guard let listener = FilaProtocol.serviceName.withCString({
            filaCreateMachServiceConnection($0, controlQueue, FilaXPCFlag.listener)
        }) else { throw DaemonError.listenerUnavailable }
        self.listener = listener

        for number in [SIGTERM, SIGINT] {
            // Caught handler resets to SIG_DFL at exec; SIG_IGN would leak to terminal children.
            signal(number) { _ in }
            let source = DispatchSource.makeSignalSource(signal: number, queue: controlQueue)
            source.setEventHandler { [weak self] in self?.stop() }
            source.activate()
            terminationSources.append(source)
        }

        xpc_connection_set_event_handler(listener) { [weak self] event in
            autoreleasepool { self?.accept(event) }
        }
        xpc_connection_activate(listener)
        scheduleIdleExit()
    }

    private func accept(_ event: xpc_object_t) {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard xpc_get_type(event) == FilaXPC.typeConnection else { return }
        guard listener != nil else {
            xpc_connection_cancel(event)
            return
        }
        guard let peerProcessIdentifier = authenticator.authenticate(event) else {
            FilaLog.warning("peer rejected")
            xpc_connection_cancel(event)
            scheduleIdleExit()
            return
        }
        FilaLog.info("peer accepted pid \(peerProcessIdentifier)")

        let key = ObjectIdentifier(event as AnyObject)
        peers[key] = Peer(connection: event)
        xpc_connection_set_target_queue(event, controlQueue)
        xpc_connection_set_event_handler(event) { [weak self] message in
            autoreleasepool { self?.handle(message, key: key) }
        }
        xpc_connection_activate(event)
    }

    private func handle(_ message: xpc_object_t, key: ObjectIdentifier) {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard let peer = peers[key] else { return }
        guard xpc_get_type(message) == FilaXPC.typeDictionary else {
            peerInvalidated(key)
            return
        }
        guard let reply = xpc_dictionary_create_reply(message) else { return }

        let operation = FilaOperation(rawValue: xpc_dictionary_get_uint64(message, FilaWireKey.operation))
        do {
            guard let operation else { throw FilaFailure(code: .invalidRequest) }
            try perform(operation, message: message, into: reply, peer: peer)
            xpc_dictionary_set_int64(reply, FilaWireKey.code, FilaReplyCode.success.rawValue)
            // Skip fetchLog so log-viewer polling does not fill the ring buffer.
            if operation != .fetchLog {
                FilaLog.verbose("\(operation.name) \(FilaLog.requestPath(message)) ok")
            }
        } catch let failure as FilaFailure {
            failure.encode(into: reply)
            FilaLog.log(
                FilaLog.level(for: failure.code),
                "\(operation?.name ?? "?") \(FilaLog.requestPath(message)) \(FilaLog.describe(failure))",
            )
        } catch {
            xpc_dictionary_set_int64(reply, FilaWireKey.code, FilaReplyCode.operationFailed.rawValue)
            FilaLog.error("\(operation?.name ?? "?") \(FilaLog.requestPath(message)) failed")
        }
        xpc_connection_send_message(peer.connection, reply)

        if operation == .goodbye {
            xpc_connection_cancel(peer.connection)
            peerInvalidated(key)
        }
    }

    // MARK: - Operations

    private func perform(_ operation: FilaOperation, message: xpc_object_t, into reply: xpc_object_t, peer: Peer) throws {
        switch operation {
        case .hello:
            xpc_dictionary_set_uint64(reply, FilaWireKey.version, FilaProtocol.version)
            xpc_dictionary_set_string(reply, FilaWireKey.installRoot, InstallRoot.current)

        case .listDirectory:
            let page = try peer.listings.page(
                directory: string(FilaWireKey.path, in: message),
                cursor: xpc_dictionary_get_uint64(message, FilaWireKey.cursor),
            )
            let entries = xpc_array_create(nil, 0)
            for node in page.entries { xpc_array_set_value(entries, FilaXPC.arrayAppend, node.encoded()) }
            xpc_dictionary_set_value(reply, FilaWireKey.entries, entries)
            xpc_dictionary_set_uint64(reply, FilaWireKey.cursor, page.cursor)

        case .closeDirectory:
            peer.listings.close(cursor: xpc_dictionary_get_uint64(message, FilaWireKey.cursor))

        case .statPath:
            let details = try operations.details(of: string(FilaWireKey.path, in: message))
            xpc_dictionary_set_value(reply, FilaWireKey.details, details.encoded())

        case .openPath:
            let descriptor = try operations.open(
                string(FilaWireKey.path, in: message),
                flags: Int32(truncatingIfNeeded: xpc_dictionary_get_int64(message, FilaWireKey.openFlags)),
                mode: mode_t(truncatingIfNeeded: xpc_dictionary_get_uint64(message, FilaWireKey.mode)),
            )
            // XPC duplicates the descriptor; close ours immediately to avoid fd leaks.
            defer { close(descriptor) }
            xpc_dictionary_set_fd(reply, FilaWireKey.descriptor, descriptor)

        case .createNode:
            guard let template = NodeTemplate(decoding: message) else { throw FilaFailure(code: .invalidRequest) }
            try operations.create(template, at: string(FilaWireKey.path, in: message), mode: optionalMode(FilaWireKey.mode, in: message))

        case .rename:
            try operations.rename(
                string(FilaWireKey.path, in: message),
                to: string(FilaWireKey.destination, in: message),
                exclusive: xpc_dictionary_get_bool(message, FilaWireKey.exclusive),
                overrideGuard: xpc_dictionary_get_bool(message, FilaWireKey.overrideGuard),
            )

        case .removeNode:
            try operations.removeNode(
                at: string(FilaWireKey.path, in: message),
                directory: xpc_dictionary_get_bool(message, FilaWireKey.removeDirectory),
                overrideGuard: xpc_dictionary_get_bool(message, FilaWireKey.overrideGuard),
            )

        case .setAttributes:
            guard let value = xpc_dictionary_get_value(message, FilaWireKey.attributes),
                  let change = AttributeChange(decoding: value) else { throw FilaFailure(code: .invalidRequest) }
            let path = try string(FilaWireKey.path, in: message)
            let outcome = try operations.setAttributes(change, at: path)
            if outcome.unchangedSharedFiles > 0 {
                FilaLog.warning("\(outcome.unchangedSharedFiles) hard-linked file(s) beneath \(path) left unchanged")
                xpc_dictionary_set_uint64(reply, FilaWireKey.unchangedSharedFiles, UInt64(outcome.unchangedSharedFiles))
            }

        case .replaceItem:
            try operations.replaceItem(at: string(FilaWireKey.destination, in: message), withTemporary: string(FilaWireKey.path, in: message))

        case .mountPoints:
            let mounts = xpc_array_create(nil, 0)
            for mount in try operations.mountPoints() { xpc_array_set_value(mounts, FilaXPC.arrayAppend, mount.encoded()) }
            xpc_dictionary_set_value(reply, FilaWireKey.mounts, mounts)

        case .volumeInfo:
            let volume = try operations.volumeInfo(for: string(FilaWireKey.path, in: message))
            xpc_dictionary_set_value(reply, FilaWireKey.volume, volume.encoded())

        case .readExtendedAttribute:
            let value = try operations.extendedAttribute(string(FilaWireKey.attributeName, in: message), at: string(FilaWireKey.path, in: message))
            value.withUnsafeBytes { xpc_dictionary_set_data(reply, FilaWireKey.attributeValue, $0.baseAddress, $0.count) }

        case .startJob:
            guard let request = JobRequest(decoding: message) else { throw FilaFailure(code: .invalidRequest) }
            xpc_dictionary_set_uint64(reply, FilaWireKey.jobIdentifier, startJob(request, peer: peer))

        case .cancelJob:
            let identifier = xpc_dictionary_get_uint64(message, FilaWireKey.jobIdentifier)
            if let ephemeral = peer.jobs[identifier] {
                ephemeral.cancel()
            } else {
                persistentJobs[identifier]?.job.cancel()
            }

        case .listJobs:
            let snapshots = xpc_array_create(nil, 0)
            for persistent in persistentJobs.values.sorted(by: { $0.identifier < $1.identifier }) {
                persistent.attach(key: peer.key, connection: peer.connection)
                xpc_array_set_value(snapshots, FilaXPC.arrayAppend, persistent.snapshot().encoded())
            }
            for completed in completedJobs {
                xpc_array_set_value(snapshots, FilaXPC.arrayAppend, completed.encoded())
            }
            xpc_dictionary_set_value(reply, FilaWireKey.jobs, snapshots)

        case .setAppForeground:
            peer.isForeground = xpc_dictionary_get_bool(message, FilaWireKey.appForeground)

        case .fetchLog:
            let request = FilaLog.Record.decodeRequest(message)
            if let level = request.level, level != FilaLog.minimumLevel {
                FilaLog.minimumLevel = level
                FilaLog.log(level, "log level is now \(level.tag)")
            }
            let snapshot = FilaLog.snapshot(since: request.sequence)
            FilaLog.Record.encodeReply(snapshot.records, dropped: snapshot.dropped, into: reply)

        case .openTerminal:
            try openTerminal(message, into: reply, peer: peer)

        case .closeTerminal:
            let owner = optionalString(FilaWireKey.terminalOwner, in: message)
            if let owner, owner != peer.terminalOwner { throw FilaFailure(code: .invalidRequest) }
            let process = peer.terminals[xpc_dictionary_get_uint64(message, FilaWireKey.terminalIdentifier)]
            process?.terminate()
            // Entry stays until watch() reaps the direct child so per-peer limits track live processes.
            xpc_dictionary_set_bool(reply, FilaWireKey.terminalExited, owner != nil && process == nil)

        case .goodbye:
            break

        case .jobEvent, .searchResult:
            throw FilaFailure(code: .invalidRequest)
        }
    }

    private func openTerminal(_ message: xpc_object_t, into reply: xpc_object_t, peer: Peer) throws {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard peer.terminals.count < FilaProtocol.terminalSessionsPerPeer else {
            throw FilaFailure(code: .notPermitted, systemError: EMFILE)
        }
        guard let user = TerminalUser(rawValue: xpc_dictionary_get_int64(message, FilaWireKey.terminalUser)) else {
            throw FilaFailure(code: .invalidRequest)
        }
        let package = optionalString(FilaWireKey.package, in: message)
        let launch = try operations.openTerminal(TerminalRequest(
            executable: optionalString(FilaWireKey.path, in: message),
            package: package,
            user: user,
            redirectsScriptInterpreter: xpc_dictionary_get_bool(message, FilaWireKey.redirectsScriptInterpreter),
            workingDirectory: optionalString(FilaWireKey.workingDirectory, in: message),
            columns: UInt16(truncatingIfNeeded: xpc_dictionary_get_uint64(message, FilaWireKey.columns)),
            rows: UInt16(truncatingIfNeeded: xpc_dictionary_get_uint64(message, FilaWireKey.rows)),
        ))
        defer { close(launch.descriptor) }

        let identifier = nextTerminalIdentifier
        nextTerminalIdentifier &+= 1
        peer.terminals[identifier] = launch.process
        liveTerminalCount += 1
        let key = peer.key
        launch.process.watch { [weak self] in
            self?.controlQueue.async {
                guard let self else { return }
                self.peers[key]?.terminals[identifier] = nil
                self.liveTerminalCount -= 1
                FilaLog.info("terminal \(identifier) reaped")
                self.scheduleIdleExit()
            }
        }

        FilaLog.info("terminal \(identifier) \(launch.executable)\(package.map { " -i \($0)" } ?? "") via \(launch.launcher) uid \(launch.userIdentifier)")
        xpc_dictionary_set_fd(reply, FilaWireKey.descriptor, launch.descriptor)
        xpc_dictionary_set_uint64(reply, FilaWireKey.terminalIdentifier, identifier)
        xpc_dictionary_set_string(reply, FilaWireKey.terminalOwner, peer.terminalOwner)
        xpc_dictionary_set_string(reply, FilaWireKey.path, launch.executable)
        xpc_dictionary_set_uint64(reply, FilaWireKey.userIdentifier, UInt64(launch.userIdentifier))
    }

    private func startJob(_ request: JobRequest, peer: Peer) -> UInt64 {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        let identifier = nextJobIdentifier
        nextJobIdentifier &+= 1

        let job = FileJob(request: request, operations: operations)
        runningJobCount += 1
        FilaLog.info(
            "job \(identifier) \(request.kind) \(request.sources.count) source(s)"
                + " → \(request.destination ?? "-")"
                + (request.useTrash ? " trash" : "")
                + (request.overrideGuard ? " override" : ""),
        )

        let queue: DispatchQueue = switch request.kind {
        case .search: searchQueue
        case .compress, .extract: archiveQueue
        case .copy, .move, .delete, .restore: jobQueue
        }

        if request.kind.persistsAcrossDisconnect {
            let taskID = request.taskID ?? UUID()
            let persistent = PersistentJob(
                identifier: identifier,
                taskID: taskID,
                request: request,
                job: job,
            )
            persistent.attach(key: peer.key, connection: peer.connection)
            persistentJobs[identifier] = persistent
            queue.async { [weak self] in
                let outcome = job.run { progress in
                    persistent.report(progress)
                } matches: { _ in
                } note: { line in
                    FilaLog.warning("job \(identifier) \(line)")
                }
                let skipped = job.skippedItems
                FilaLog.log(FilaLog.level(for: outcome.code), "job \(identifier) \(outcome.path ?? "-") \(FilaLog.describe(outcome))")
                let summarizedSources = Array(request.sources.prefix(DaemonJobStore.maximumSourcesPerSnapshot))
                let snapshot = JobSnapshot(
                    identifier: identifier,
                    taskID: taskID,
                    kind: request.kind,
                    sources: summarizedSources,
                    destination: request.destination,
                    status: .completed(outcome, skipped: skipped),
                )
                // Deliver completion on `controlQueue` so `listJobs` is strictly serialized with completion.
                self?.controlQueue.async { self?.persistentJobFinished(persistent, outcome: outcome, skipped: skipped, snapshot: snapshot) }
            }
            return identifier
        }

        peer.jobs[identifier] = job
        // Paced so a suspended peer cannot back up events past launchd's 6 MB jetsam cap.
        let events = XPCEventPacer(connection: peer.connection)
        let key = peer.key
        queue.async { [weak self] in
            let outcome = job.run { progress in
                events.sendLatest(JobEvent.progress(progress).encoded(jobIdentifier: identifier))
            } matches: { batch in
                events.sendInOrder(batch.encoded(jobIdentifier: identifier)) { job.isCancelled }
            } note: { line in
                FilaLog.warning("job \(identifier) \(line)")
            }
            FilaLog.log(FilaLog.level(for: outcome.code), "job \(identifier) \(outcome.path ?? "-") \(FilaLog.describe(outcome))")
            events.finish(JobEvent.completed(outcome, skipped: job.skippedItems).encoded(jobIdentifier: identifier))
            self?.controlQueue.async { self?.jobFinished(identifier, key: key) }
        }
        return identifier
    }

    private func jobFinished(_ identifier: UInt64, key: ObjectIdentifier) {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        peers[key]?.jobs[identifier] = nil
        runningJobCount -= 1
        scheduleIdleExit()
    }

    private func persistentJobFinished(_ persistent: PersistentJob, outcome: FilaFailure, skipped: Int64, snapshot: JobSnapshot) {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        persistent.complete(outcome, skipped: skipped)
        persistentJobs[snapshot.identifier] = nil
        runningJobCount -= 1
        completedJobs.removeAll { $0.taskID == snapshot.taskID }
        completedJobs.append(snapshot)
        if completedJobs.count > DaemonJobStore.defaultLimit {
            completedJobs.removeFirst(completedJobs.count - DaemonJobStore.defaultLimit)
        }
        jobStore.record(snapshot)
        if outcome.code != .cancelled,
           let notification = persistent.notification,
           !peers.values.contains(where: \.isForeground)
        {
            pendingNotifications += 1
            DaemonNotificationPoster.post(
                taskID: persistent.taskID,
                notification: notification,
                outcome: outcome,
                skipped: skipped
            ) { [weak self] in
                guard let self else { return }
                controlQueue.async {
                    self.pendingNotifications -= 1
                    self.scheduleIdleExit()
                }
            }
        }
        scheduleIdleExit()
    }

    // MARK: - Lifetime

    private func stop() {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard let listener else { return }
        self.listener = nil
        xpc_connection_cancel(listener)
        FilaLog.info("filad stopping; cancelling owned work")
        for persistent in persistentJobs.values { persistent.job.cancel() }
        for peer in Array(peers.values) {
            xpc_connection_cancel(peer.connection)
            peerInvalidated(peer.key)
        }
        scheduleIdleExit()
    }

    private func peerInvalidated(_ key: ObjectIdentifier) {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard let peer = peers.removeValue(forKey: key) else { return }
        for persistent in persistentJobs.values { persistent.detach(key: key) }
        FilaLog.info("peer gone, \(peer.jobs.count) ephemeral job(s) cancelled, \(persistentJobs.count) background job(s) continuing")
        peer.listings.closeAll()
        for job in peer.jobs.values { job.cancel() }
        for terminal in peer.terminals.values { terminal.terminate() }
        scheduleIdleExit()
    }

    private func scheduleIdleExit() {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        idleGeneration &+= 1
        let scheduledGeneration = idleGeneration
        let delay: DispatchTimeInterval = listener == nil ? .seconds(0) : Self.idleExitDelay
        controlQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, idleGeneration == scheduledGeneration,
                  peers.isEmpty, runningJobCount == 0, liveTerminalCount == 0, pendingNotifications == 0 else { return }
            FilaLog.info("filad idle, exiting")
            exit(EXIT_SUCCESS)
        }
    }

    // MARK: - Decoding

    private func string(_ key: String, in message: xpc_object_t) throws -> String {
        guard let value = xpc_dictionary_get_string(message, key) else { throw FilaFailure(code: .invalidRequest) }
        return String(cString: value)
    }

    private func optionalString(_ key: String, in message: xpc_object_t) -> String? {
        xpc_dictionary_get_string(message, key).map { String(cString: $0) }
    }

    private func optionalMode(_ key: String, in message: xpc_object_t) -> mode_t? {
        xpc_dictionary_get_value(message, key) != nil ? mode_t(truncatingIfNeeded: xpc_dictionary_get_uint64(message, key)) : nil
    }
}

enum DaemonError: Error {
    case listenerUnavailable
}
