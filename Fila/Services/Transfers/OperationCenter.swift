import FilaClient
import FilaLog
import FilaProtocol
import FilaRemote
import Foundation
import UIKit

extension Notification.Name {
    static let filaOperationsChanged = Notification.Name("wiki.qaq.fila.sidebar")
    static let filaJobFinished = Notification.Name("wiki.qaq.fila.job.finished")
}

@MainActor
final class OperationCenter: ObservableObject {
    private struct Breadcrumb: Codable {
        let id: UUID
        let kind: String
        let title: String
        let subtitle: String
        let affected: [String]
    }

    @Published private(set) var operations: [Operation] = []

    unowned let session: FileSession

    private var earlyCompletions: [UInt64: (outcome: FilaFailure, skipped: Int64)] = [:]
    private var startsInFlight = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var pendingBreadcrumbs: [Breadcrumb] = []
    private var settledDaemonTaskIDs: [UUID] = []
    private var launchReconciled = false
    private var pendingFailMissingPersistent = false
    private var reconcileTask: Task<Void, Never>?

    private static let finishedLimit = 20
    private static let settledDaemonLimit = 50
    private static let breadcrumbKey = "wiki.qaq.fila.operations.inflight"
    private static let settledDaemonKey = "wiki.qaq.fila.operations.settledDaemon"

    init(session: FileSession) {
        self.session = session
        settledDaemonTaskIDs = Self.loadSettledDaemonTaskIDs()
        pendingBreadcrumbs = Self.loadBreadcrumbs()
        Task { [weak self] in
            for await update in session.link.jobEvents {
                self?.apply(update)
            }
        }
        session.link.onLinkLost = { [weak self] in
            Task { @MainActor in self?.handleLinkLost() }
        }
        Task { [weak self] in
            self?.reconcileDaemonJobs()
        }
    }

    private func handleLinkLost() {
        var ephemeralLost: [UUID] = []
        var hasPersistentDaemonJobs = false
        for operation in operations where operation.isRunning {
            guard case .job = operation.control else { continue }
            if operation.persistsInDaemon {
                hasPersistentDaemonJobs = true
            } else {
                ephemeralLost.append(operation.id)
            }
        }
        earlyCompletions.removeAll()
        if !ephemeralLost.isEmpty {
            FilaLog.warning("link lost, \(ephemeralLost.count) ephemeral job(s) ended with it")
            for identity in ephemeralLost {
                finish(identity, FilaFailure(code: .operationFailed, systemError: ECONNRESET))
            }
        }
        if hasPersistentDaemonJobs {
            FilaLog.info("link lost, re-attaching persistent daemon job(s)")
            reconcileDaemonJobs(failMissingPersistent: true)
        }
    }

    func reconcileDaemonJobs(failMissingPersistent: Bool = false) {
        if failMissingPersistent { pendingFailMissingPersistent = true }
        reconcileTask?.cancel()
        let delayForLinkRecovery = failMissingPersistent
        reconcileTask = Task { [weak self] in
            guard let self else { return }
            if delayForLinkRecovery {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
            }
            _ = await session.ready()
            guard !Task.isCancelled else { return }
            startsInFlight += 1
            defer {
                startsInFlight -= 1
                if startsInFlight == 0 { earlyCompletions.removeAll() }
            }
            let snapshots: [JobSnapshot]
            do {
                snapshots = try await session.perform(retryOnDisconnect: true) { try await $0.listJobs() }
            } catch {
                FilaLog.warning("failed to list daemon jobs: \(error)")
                let shouldFailMissing = pendingFailMissingPersistent
                pendingFailMissingPersistent = false
                if shouldFailMissing { failAllRunningPersistentDaemonJobs() }
                finalizeUnmatchedBreadcrumbs()
                return
            }
            guard !Task.isCancelled else { return }
            let shouldFailMissing = pendingFailMissingPersistent
            pendingFailMissingPersistent = false
            applyDaemonSnapshots(snapshots, failMissingPersistent: shouldFailMissing)
            finalizeUnmatchedBreadcrumbs()
        }
    }

    private func applyDaemonSnapshots(_ snapshots: [JobSnapshot], failMissingPersistent: Bool) {
        var matchedRunningIDs = Set<UUID>()

        for snapshot in snapshots {
            guard let kind = Kind(jobKind: snapshot.kind) else { continue }
            switch snapshot.status {
            case let .running(progress):
                matchedRunningIDs.insert(snapshot.taskID)
                let breadcrumb = removePendingBreadcrumb(id: snapshot.taskID)
                if let index = operations.firstIndex(where: { $0.id == snapshot.taskID && $0.isRunning }) {
                    operations[index].control = .job(snapshot.identifier)
                    operations[index].persistsInDaemon = snapshot.kind.persistsAcrossDisconnect
                    operations[index].state = .running(progress ?? operations[index].progress)
                } else if !operations.contains(where: { $0.id == snapshot.taskID }) {
                    let affected = Self.affectedDirectories(sources: snapshot.sources, destination: snapshot.destination)
                    let subtitle = breadcrumb?.subtitle ?? Self.describe(snapshot.sources, destination: snapshot.destination)
                    let operation = Operation(
                        id: snapshot.taskID,
                        kind: kind,
                        title: breadcrumb?.title ?? kind.runningTitle,
                        subtitle: subtitle,
                        logSubject: Self.describeForLog(snapshot.sources, destination: snapshot.destination),
                        state: .running(progress),
                        affected: breadcrumb?.affected.isEmpty == false ? breadcrumb!.affected : affected,
                        control: .job(snapshot.identifier),
                        persistsInDaemon: snapshot.kind.persistsAcrossDisconnect,
                        undo: nil,
                        feedback: .automatic,
                    )
                    append(operation)
                }
                if let early = earlyCompletions.removeValue(forKey: snapshot.identifier) {
                    finish(snapshot.taskID, early.outcome, skipped: early.skipped)
                }
            case let .completed(failure, skipped):
                matchedRunningIDs.insert(snapshot.taskID)
                if let index = operations.firstIndex(where: { $0.id == snapshot.taskID && $0.isRunning }) {
                    let identity = operations[index].id
                    finish(identity, failure, skipped: skipped)
                } else if let breadcrumb = removePendingBreadcrumb(id: snapshot.taskID),
                          !settledDaemonTaskIDs.contains(snapshot.taskID) {
                    markDaemonTaskSettled(snapshot.taskID)
                    let affected = breadcrumb.affected.isEmpty
                        ? Self.affectedDirectories(sources: snapshot.sources, destination: snapshot.destination)
                        : breadcrumb.affected
                    let operation = Operation(
                        id: snapshot.taskID,
                        kind: kind,
                        title: breadcrumb.title,
                        subtitle: breadcrumb.subtitle,
                        logSubject: Self.describeForLog(snapshot.sources, destination: snapshot.destination),
                        state: .finished(failure),
                        affected: affected,
                        control: nil,
                        persistsInDaemon: snapshot.kind.persistsAcrossDisconnect,
                        undo: nil,
                        feedback: .automatic,
                        skippedItems: skipped,
                    )
                    append(operation)
                    session.local.invalidate(affected)
                    NotificationCenter.default.post(name: .filaJobFinished, object: affected, userInfo: ["kind": kind.rawValue])
                    announce(operation)
                }
            }
        }

        if failMissingPersistent {
            let missing = operations.compactMap { operation -> UUID? in
                guard operation.isRunning, operation.isDaemonJob, operation.persistsInDaemon,
                      !matchedRunningIDs.contains(operation.id) else { return nil }
                return operation.id
            }
            for identity in missing {
                finish(identity, FilaFailure(code: .operationFailed, systemError: ECONNRESET))
            }
        }
        changed()
        writeBreadcrumb()
        updateBackgroundTask()
    }

    private func failAllRunningPersistentDaemonJobs() {
        let running = operations.compactMap { operation -> UUID? in
            guard operation.isRunning, operation.isDaemonJob, operation.persistsInDaemon else { return nil }
            return operation.id
        }
        for identity in running {
            finish(identity, FilaFailure(code: .operationFailed, systemError: ECONNRESET))
        }
    }

    private func removePendingBreadcrumb(id: UUID) -> Breadcrumb? {
        guard let index = pendingBreadcrumbs.firstIndex(where: { $0.id == id }) else { return nil }
        return pendingBreadcrumbs.remove(at: index)
    }

    private func finalizeUnmatchedBreadcrumbs() {
        guard !launchReconciled else { return }
        launchReconciled = true
        let remaining = pendingBreadcrumbs
        pendingBreadcrumbs.removeAll()
        writeBreadcrumb()
        guard !remaining.isEmpty else { return }
        var added = false
        for item in remaining {
            guard let kind = Kind(rawValue: item.kind),
                  !operations.contains(where: { $0.id == item.id }) else { continue }
            let operation = Operation(
                id: item.id,
                kind: kind,
                title: item.title,
                subtitle: item.subtitle,
                state: .interrupted,
                affected: item.affected,
                control: nil,
                undo: nil,
            )
            place(operation)
            added = true
        }
        guard added else { return }
        trimFinished()
        changed()
        Task { [weak self] in
            guard let self, operations.contains(where: { if case .interrupted = $0.state { true } else { false } }) else { return }
            FeedbackAlert.show(
                String(localized: "Task Stopped"),
                message: String(localized: "Fila closed before the task finished. Start it again."),
            )
        }
    }

    private static func affectedDirectories(sources: [String], destination: String?) -> [String] {
        var directories = sources.map { ($0 as NSString).deletingLastPathComponent }
        if let destination {
            directories.append(destination)
            directories.append((destination as NSString).deletingLastPathComponent)
        }
        return Array(Set(directories))
    }

    // MARK: - Daemon jobs

    func copy(_ paths: [String], to destination: String, overwrite: Bool = false, whenFinished: (() -> Void)? = nil) {
        begin(
            JobRequest(kind: .copy, sources: paths, destination: destination, overwrite: overwrite),
            kind: .copy,
            subtitle: Self.describe(paths, destination: destination),
            whenFinished: whenFinished,
        )
    }

    func move(_ paths: [String], to destination: String, overwrite: Bool = false) {
        begin(JobRequest(kind: .move, sources: paths, destination: destination, overwrite: overwrite), kind: .move, subtitle: Self.describe(paths, destination: destination))
    }

    func trash(
        _ paths: [String],
        feedback: Feedback = .automatic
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
            feedback: feedback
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
        let taskID = request.taskID ?? UUID()
        var request = request
        request.taskID = taskID
        if request.kind.persistsAcrossDisconnect, request.notification == nil {
            request.notification = TaskNotifications.daemonNotification(for: kind, subtitle: subtitle)
        }
        let directories = Self.affectedDirectories(sources: request.sources, destination: request.destination)
        startsInFlight += 1
        defer {
            startsInFlight -= 1
            if startsInFlight == 0 { earlyCompletions.removeAll() }
        }
        let identifier = try await session.perform { try await $0.startJob(request) }
        // A concurrent `reconcileDaemonJobs()` may already have attached this taskID while `startJob` awaited XPC.
        if let existing = operations.firstIndex(where: { $0.id == taskID }) {
            switch operations[existing].state {
            case .running:
                operations[existing].title = title
                operations[existing].subtitle = subtitle
                operations[existing].logSubject = Self.describeForLog(request.sources, destination: request.destination)
                operations[existing].affected = directories
                operations[existing].control = .job(identifier)
                operations[existing].persistsInDaemon = request.kind.persistsAcrossDisconnect
                operations[existing].undo = undo
                operations[existing].feedback = feedback
                operations[existing].whenFinished = whenFinished
                changed()
                if let early = earlyCompletions.removeValue(forKey: identifier) {
                    finish(taskID, early.outcome, skipped: early.skipped)
                }
            case let .finished(failure):
                whenFinished?(failure)
            case .interrupted:
                whenFinished?(FilaFailure(code: .operationFailed, systemError: ECONNRESET))
            }
            return identifier
        }
        // `filad` resets job IDs per daemon run; retire any stale row still holding this ID.
        if let staleIndex = index(ofJob: identifier) {
            var stale = operations.remove(at: staleIndex)
            stale.state = .interrupted
            stale.control = nil
            stale.undo = nil
            let completion = stale.whenFinished
            stale.whenFinished = nil
            place(stale)
            trimFinished()
            completion?(FilaFailure(code: .operationFailed, systemError: ECONNRESET))
        }
        let operation = Operation(
            id: taskID,
            kind: kind,
            title: title,
            subtitle: subtitle,
            logSubject: Self.describeForLog(request.sources, destination: request.destination),
            state: .running(nil),
            affected: directories,
            control: .job(identifier),
            persistsInDaemon: request.kind.persistsAcrossDisconnect,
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
        feedback: Feedback = .automatic
    ) async throws -> FilaFailure {
        try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                do {
                    _ = try await startJob(
                        request,
                        kind: kind,
                        title: kind.runningTitle,
                        subtitle: subtitle,
                        undo: undo,
                        feedback: feedback,
                    ) { continuation.resume(returning: $0) }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func begin(
        _ request: JobRequest,
        kind: Kind,
        subtitle: String,
        undo: Undo? = nil,
        whenFinished: (() -> Void)? = nil,
    ) {
        guard !request.sources.isEmpty else {
            whenFinished?()
            return
        }
        let logSubject = Self.describeForLog(request.sources, destination: request.destination)
        Task { [weak self] in
            guard let self else {
                whenFinished?()
                return
            }
            do {
                try await startJob(
                    request,
                    kind: kind,
                    title: kind.runningTitle,
                    subtitle: subtitle,
                    undo: undo,
                    whenFinished: whenFinished.map { finish in { _ in finish() } },
                )
            } catch {
                whenFinished?()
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
                FilaLog.error("\(kind.rawValue) failed: \((error as NSError).domain) \((error as NSError).code)")
                self?.finish(identity, FilaFailure(code: .operationFailed, path: Self.failedPath(error)), message: FailureMessage.text(for: error))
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

    private func finish(_ identity: UUID, _ failure: FilaFailure, skipped: Int64 = 0, message: String? = nil) {
        guard let index = operations.firstIndex(where: { $0.id == identity }),
              operations[index].isRunning else { return }
        let wasPersistentDaemonJob = operations[index].isDaemonJob && operations[index].persistsInDaemon
        operations[index].state = .finished(failure)
        operations[index].skippedItems = skipped
        operations[index].failureMessage = message
        operations[index].control = nil
        if failure.code != .success { operations[index].undo = nil }
        FilaLog.log(
            FilaLog.level(for: failure.code),
            "\(operations[index].kind.rawValue) \(operations[index].logged) \(FilaLog.describe(failure))",
        )
        var finished = operations.remove(at: index)
        let completion = finished.whenFinished
        finished.whenFinished = nil
        if wasPersistentDaemonJob { markDaemonTaskSettled(finished.id) }
        place(finished)
        trimFinished()
        session.local.invalidate(finished.affected)
        NotificationCenter.default.post(name: .filaJobFinished, object: finished.affected, userInfo: ["kind": finished.kind.rawValue])
        announce(finished)
        let daemonNotifies = wasPersistentDaemonJob && session.hello?.isPrivileged == true
        if !daemonNotifies {
            TaskNotifications.shared.notifyCompletion(of: finished)
        }
        changed()
        writeBreadcrumb()
        updateBackgroundTask()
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
        updateBackgroundTask()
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
        if let failure = operation.failure, let summary = operation.failureSummary {
            guard operation.feedback == .automatic else { return }
            FeedbackAlert.show(
                FailureText.title(for: failure),
                message: summary,
                offersSettings: operation.kind == .download && NetworkReachability.shared.isDenied,
            )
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
            || operation.kind == .download
        else { return }
        Toast.show(operation.kind.completionTitle)
    }

    // MARK: - Background execution & breadcrumbs

    private func updateBackgroundTask() {
        let hasActiveWork = operations.contains { $0.isRunning && !$0.kind.isInstant }
        if hasActiveWork, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "wiki.qaq.fila.operations") { [weak self] in
                Task { @MainActor in self?.endBackgroundTask() }
            }
        } else if !hasActiveWork {
            endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func markDaemonTaskSettled(_ id: UUID) {
        settledDaemonTaskIDs.removeAll { $0 == id }
        settledDaemonTaskIDs.append(id)
        if settledDaemonTaskIDs.count > Self.settledDaemonLimit {
            settledDaemonTaskIDs.removeFirst(settledDaemonTaskIDs.count - Self.settledDaemonLimit)
        }
        UserDefaults.standard.set(settledDaemonTaskIDs.map(\.uuidString), forKey: Self.settledDaemonKey)
    }

    private static func loadSettledDaemonTaskIDs() -> [UUID] {
        let stored = UserDefaults.standard.stringArray(forKey: settledDaemonKey) ?? []
        return stored.compactMap(UUID.init(uuidString:))
    }

    private func writeBreadcrumb() {
        var inFlight = pendingBreadcrumbs
        let existingIDs = Set(inFlight.map(\.id))
        for operation in operations where operation.isRunning && !operation.kind.isInstant && !existingIDs.contains(operation.id) {
            inFlight.append(Breadcrumb(
                id: operation.id,
                kind: operation.kind.rawValue,
                title: operation.title,
                subtitle: operation.subtitle,
                affected: operation.affected,
            ))
        }
        let defaults = UserDefaults.standard
        if inFlight.isEmpty {
            defaults.removeObject(forKey: Self.breadcrumbKey)
        } else if let encoded = try? JSONEncoder().encode(inFlight) {
            defaults.set(encoded, forKey: Self.breadcrumbKey)
        }
    }

    private static func loadBreadcrumbs() -> [Breadcrumb] {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: breadcrumbKey),
           let decoded = try? JSONDecoder().decode([Breadcrumb].self, from: data) {
            return decoded
        }
        // Upgrade legacy string-array breadcrumbs written by earlier versions.
        let legacy = defaults.array(forKey: breadcrumbKey) as? [[String]] ?? []
        return legacy.compactMap { row in
            guard row.count == 3 else { return nil }
            return Breadcrumb(id: UUID(), kind: row[0], title: row[1], subtitle: row[2], affected: [])
        }
    }
}
