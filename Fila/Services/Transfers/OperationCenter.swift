import FilaClient
import FilaLog
import FilaProtocol
import Foundation

extension Notification.Name {
    static let filaOperationsChanged = Notification.Name("wiki.qaq.fila.sidebar")
    static let filaJobFinished = Notification.Name("wiki.qaq.fila.job.finished")
}

@MainActor
final class OperationCenter: ObservableObject {
    @Published private(set) var operations: [Operation] = []

    unowned let session: FileSession

    private var earlyCompletions: [UInt64: (outcome: FilaFailure, skipped: Int64)] = [:]
    private var startsInFlight = 0

    private static let finishedLimit = 20
    private static let breadcrumbKey = "wiki.qaq.fila.operations.inflight"

    init(session: FileSession) {
        self.session = session
        seedInterrupted()
        Task { [weak self] in
            for await update in session.link.jobEvents {
                self?.apply(update)
            }
        }
        session.link.onLinkLost = { [weak self] in
            Task { @MainActor in self?.abandonDaemonJobs() }
        }
    }

    private func abandonDaemonJobs() {
        let lost = operations.compactMap { operation -> UUID? in
            guard operation.isRunning, case .job = operation.control else { return nil }
            return operation.id
        }
        earlyCompletions.removeAll()
        guard !lost.isEmpty else { return }
        FilaLog.warning("link lost, \(lost.count) running job(s) ended with it")
        for identity in lost {
            finish(identity, FilaFailure(code: .operationFailed, systemError: ECONNRESET))
        }
    }

    // MARK: - Daemon jobs

    func copy(_ paths: [String], to destination: String, overwrite: Bool = false) {
        begin(JobRequest(kind: .copy, sources: paths, destination: destination, overwrite: overwrite), kind: .copy, subtitle: Self.describe(paths, destination: destination))
    }

    func move(_ paths: [String], to destination: String, overwrite: Bool = false) {
        begin(JobRequest(kind: .move, sources: paths, destination: destination, overwrite: overwrite), kind: .move, subtitle: Self.describe(paths, destination: destination))
    }

    func trash(
        _ paths: [String],
        feedback: Feedback = .automatic,
        started: ((UInt64) -> Void)? = nil,
    ) async throws -> FilaFailure {
        let identity = UUID()
        var recorded: [String] = []
        for path in paths {
            guard let details = try? await session.perform(retryOnDisconnect: true, { try await $0.details(of: path) }),
                  details.node.kind == .directory || details.node.linkCount == 1 else { continue }
            recorded.append(details.path)
        }
        let undo = recorded.isEmpty || recorded.count != paths.count
            ? nil
            : Undo(title: String(localized: "Put Back")) { [weak self] in try await self?.putBack(recorded, identity: identity) }
        return try await awaitJob(
            JobRequest(kind: .delete, sources: paths, useTrash: true, trashID: identity),
            kind: .trash,
            subtitle: Self.describe(paths),
            undo: undo,
            feedback: feedback,
            started: started,
        )
    }

    @discardableResult
    func startJob(
        _ request: JobRequest,
        kind: Kind,
        title: String,
        subtitle: String,
        undo: Undo? = nil,
        feedback: Feedback = .automatic,
        whenFinished: ((FilaFailure) -> Void)? = nil,
    ) async throws -> UInt64 {
        var directories = request.sources.map { ($0 as NSString).deletingLastPathComponent }
        if let destination = request.destination {
            directories.append(destination)
            directories.append((destination as NSString).deletingLastPathComponent)
        }
        startsInFlight += 1
        defer {
            startsInFlight -= 1
            if startsInFlight == 0 { earlyCompletions.removeAll() }
        }
        let identifier = try await session.perform { try await $0.startJob(request) }
        // `filad` resets job IDs per daemon run; retire any stale row still holding this ID.
        if let stale = index(ofJob: identifier) {
            operations[stale].state = .interrupted
            operations[stale].control = nil
            operations[stale].undo = nil
            operations[stale].whenFinished?(FilaFailure(code: .operationFailed, systemError: ECONNRESET))
            operations[stale].whenFinished = nil
        }
        let operation = Operation(
            kind: kind,
            title: title,
            subtitle: subtitle,
            logSubject: Self.describeForLog(request.sources, destination: request.destination),
            state: .running(nil),
            affected: Array(Set(directories)),
            control: .job(identifier),
            undo: undo,
            feedback: feedback,
            whenFinished: whenFinished,
        )
        append(operation)
        if let early = earlyCompletions.removeValue(forKey: identifier) {
            finish(operation.id, early.outcome, skipped: early.skipped)
        }
        return identifier
    }

    func awaitJob(
        _ request: JobRequest,
        kind: Kind,
        subtitle: String,
        undo: Undo? = nil,
        feedback: Feedback = .automatic,
        started: ((UInt64) -> Void)? = nil,
    ) async throws -> FilaFailure {
        try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                do {
                    let identifier = try await startJob(
                        request,
                        kind: kind,
                        title: kind.runningTitle,
                        subtitle: subtitle,
                        undo: undo,
                        feedback: feedback,
                    ) { continuation.resume(returning: $0) }
                    started?(identifier)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func begin(_ request: JobRequest, kind: Kind, subtitle: String, undo: Undo? = nil) {
        guard !request.sources.isEmpty else { return }
        let logSubject = Self.describeForLog(request.sources, destination: request.destination)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await startJob(request, kind: kind, title: kind.runningTitle, subtitle: subtitle, undo: undo)
            } catch {
                record(
                    kind: kind,
                    subtitle: subtitle,
                    logSubject: logSubject,
                    failure: (error as? FilaFailure) ?? FilaFailure(code: .operationFailed),
                )
            }
        }
    }

    // MARK: - Single round trips & in-app work

    func rename(_ path: String, to destination: String) {
        let directory = (path as NSString).deletingLastPathComponent
        run(
            kind: .rename,
            title: Kind.rename.runningTitle,
            subtitle: Self.describe([path], destination: destination),
            affected: [directory, (destination as NSString).deletingLastPathComponent],
            undo: Undo(title: String(localized: "Undo")) { [weak self] in
                try await self?.session.perform { try await $0.rename(destination, to: path, exclusive: true) }
            },
        ) { [session] _ in
            try await session.perform { try await $0.rename(path, to: destination) }
        }
    }

    @discardableResult
    func run(
        kind: Kind,
        title: String,
        subtitle: String,
        logSubject: String? = nil,
        affected: [String],
        undo: Undo? = nil,
        feedback: Feedback = .automatic,
        whenFinished: ((FilaFailure) -> Void)? = nil,
        _ body: @escaping (@escaping (JobProgress) -> Void) async throws -> Void,
    ) -> UUID {
        let operation = Operation(
            kind: kind,
            title: title,
            subtitle: subtitle,
            logSubject: logSubject,
            state: .running(nil),
            affected: affected,
            control: nil,
            undo: undo,
            feedback: feedback,
            whenFinished: whenFinished,
        )
        let identity = operation.id
        append(operation)
        let task = Task { [weak self] in
            do {
                try await body { [weak self] progress in self?.report(identity, progress: progress) }
                self?.finish(identity, FilaFailure(code: .success))
            } catch let failure as FilaFailure {
                self?.finish(identity, failure)
            } catch is CancellationError {
                self?.finish(identity, FilaFailure(code: .cancelled))
            } catch {
                self?.finish(identity, FilaFailure(code: .operationFailed))
            }
        }
        if let index = operations.firstIndex(where: { $0.id == identity }) {
            operations[index].control = .task(task)
        }
        return identity
    }

    // MARK: - Control

    func cancel(_ operation: Operation) {
        FilaLog.info("cancel requested · \(operation.kind.rawValue) \(operation.logged)")
        switch operation.control {
        case let .job(identifier):
            Task { [weak self] in try? await self?.session.perform { try await $0.cancelJob(identifier) } }
        case let .task(task):
            task.cancel()
        case nil:
            break
        }
    }

    func undo(_ operation: Operation) {
        // Consume undo from the live row so a lingering toast cannot trigger it twice.
        guard let index = operations.firstIndex(where: { $0.id == operation.id }),
              let undo = operations[index].undo else { return }
        operations[index].undo = nil
        changed()
        run(kind: operation.kind, title: undo.title, subtitle: operation.subtitle, affected: operation.affected) { _ in
            try await undo.perform()
        }
    }

    func clearFinished() {
        operations.removeAll { !$0.isRunning }
        changed()
    }

    func operation(forJob identifier: UInt64) -> Operation? {
        index(ofJob: identifier).map { operations[$0] }
    }

    // MARK: - Events

    private func apply(_ update: JobUpdate) {
        guard let index = index(ofJob: update.identifier) else {
            if case let .completed(failure, skipped) = update.event {
                holdEarly(update.identifier, failure, skipped: skipped)
            }
            return
        }
        let identity = operations[index].id
        switch update.event {
        case let .progress(progress): report(identity, progress: progress)
        case let .completed(failure, skipped): finish(identity, failure, skipped: skipped)
        }
    }

    private func index(ofJob identifier: UInt64) -> Int? {
        operations.firstIndex {
            if case let .job(existing)? = $0.control { return existing == identifier }
            return false
        }
    }

    private func holdEarly(_ identifier: UInt64, _ failure: FilaFailure, skipped: Int64) {
        guard startsInFlight > 0 else { return }
        if earlyCompletions.count >= 16 { earlyCompletions.removeAll() }
        earlyCompletions[identifier] = (failure, skipped)
    }

    private func report(_ identity: UUID, progress: JobProgress) {
        guard let index = operations.firstIndex(where: { $0.id == identity }),
              operations[index].isRunning else { return }
        operations[index].state = .running(progress)
    }

    private func finish(_ identity: UUID, _ failure: FilaFailure, skipped: Int64 = 0) {
        guard let index = operations.firstIndex(where: { $0.id == identity }),
              operations[index].isRunning else { return }
        operations[index].state = .finished(failure)
        operations[index].skippedItems = skipped
        operations[index].control = nil
        if failure.code != .success { operations[index].undo = nil }
        FilaLog.log(
            FilaLog.level(for: failure.code),
            "\(operations[index].kind.rawValue) \(operations[index].logged) \(FilaLog.describe(failure))",
        )
        var finished = operations.remove(at: index)
        let completion = finished.whenFinished
        finished.whenFinished = nil
        place(finished)
        trimFinished()
        session.local.invalidate(finished.affected)
        NotificationCenter.default.post(name: .filaJobFinished, object: finished.affected, userInfo: ["kind": finished.kind.rawValue])
        announce(finished)
        changed()
        writeBreadcrumb()
        completion?(failure)
    }

    private func record(kind: Kind, subtitle: String, logSubject: String?, failure: FilaFailure) {
        let operation = Operation(
            kind: kind,
            title: kind.runningTitle,
            subtitle: subtitle,
            logSubject: logSubject,
            state: .finished(failure),
            affected: [],
            control: nil,
            undo: nil,
        )
        append(operation)
        announce(operation)
    }

    private func append(_ operation: Operation) {
        switch operation.state {
        case .running:
            FilaLog.info("\(operation.kind.rawValue) \(operation.logged)")
        case let .finished(failure):
            FilaLog.log(
                FilaLog.level(for: failure.code),
                "\(operation.kind.rawValue) \(operation.logged) \(FilaLog.describe(failure))",
            )
        case .interrupted:
            break
        }
        place(operation)
        trimFinished()
        changed()
        writeBreadcrumb()
    }

    private func place(_ operation: Operation) {
        let index = operation.isRunning ? 0 : operations.prefix(while: \.isRunning).count
        operations.insert(operation, at: index)
    }

    private func trimFinished() {
        var kept = 0
        operations.removeAll { operation in
            guard !operation.isRunning else { return false }
            kept += 1
            return kept > Self.finishedLimit
        }
    }

    private func changed() {
        NotificationCenter.default.post(name: .filaOperationsChanged, object: nil)
    }

    private func announce(_ operation: Operation) {
        guard operation.feedback != .silent else { return }
        if let failure = operation.failure {
            guard operation.feedback == .automatic else { return }
            FeedbackAlert.show(FailureText.title(for: failure), message: FailureText.summary(for: failure))
            return
        }
        guard operation.succeeded else { return }
        if operation.skippedItems > 0 {
            FeedbackAlert.show(
                String(localized: "Some Items Were Not Extracted"),
                message: String(localized: "Items not extracted: \(operation.skippedItems). Settings › Log lists each one and why."),
            )
            return
        }
        guard operation.undo != nil
            || operation.feedback == .successOnly
            || operation.kind.isInstant
            || operation.kind == .compress
            || operation.kind == .extract
        else { return }
        Toast.show(operation.kind.completionTitle)
    }

    // MARK: - Interrupted-job breadcrumb

    private func writeBreadcrumb() {
        let inFlight = operations
            .filter { $0.isRunning && !$0.kind.isInstant }
            .map { [$0.kind.rawValue, $0.title, $0.subtitle] }
        let defaults = UserDefaults.standard
        if inFlight.isEmpty {
            defaults.removeObject(forKey: Self.breadcrumbKey)
        } else {
            defaults.set(inFlight, forKey: Self.breadcrumbKey)
        }
    }

    private func seedInterrupted() {
        let defaults = UserDefaults.standard
        let stored = defaults.array(forKey: Self.breadcrumbKey) as? [[String]] ?? []
        guard !stored.isEmpty else { return }
        defaults.removeObject(forKey: Self.breadcrumbKey)
        operations = stored.compactMap { row in
            guard row.count == 3, let kind = Kind(rawValue: row[0]) else { return nil }
            return Operation(kind: kind, title: row[1], subtitle: row[2], state: .interrupted, affected: [], control: nil, undo: nil)
        }
        guard !operations.isEmpty else { return }
        // Defer one hop so the scene window is attached before presenting.
        Task { [weak self] in
            guard let self, !self.operations.isEmpty else { return }
            FeedbackAlert.show(
                String(localized: "Task Stopped"),
                message: String(localized: "Fila closed before the task finished. Start it again."),
            )
        }
    }
}
