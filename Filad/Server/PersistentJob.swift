import FilaFileOps
import FilaProtocol
import Foundation
import XPC

/// Owns a daemon-side background job that outlives its originating XPC peer and
/// broadcasts live progress/completion events to any attached peer connection.
final class PersistentJob: @unchecked Sendable {
    let identifier: UInt64
    let taskID: UUID
    let kind: FilaJobKind
    let sources: [String]
    let destination: String?
    let notification: JobNotification?
    let job: FileJob

    private let lock = NSLock()
    private var pacers: [ObjectIdentifier: XPCEventPacer] = [:]
    private var latestProgress: JobProgress?
    private var finished = false

    init(identifier: UInt64, taskID: UUID, request: JobRequest, job: FileJob) {
        self.identifier = identifier
        self.taskID = taskID
        kind = request.kind
        sources = request.sources
        destination = request.destination
        notification = request.notification
        self.job = job
    }

    func attach(key: ObjectIdentifier, connection: xpc_connection_t) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, pacers[key] == nil else { return }
        pacers[key] = XPCEventPacer(connection: connection)
    }

    func detach(key: ObjectIdentifier) {
        lock.lock()
        pacers[key] = nil
        lock.unlock()
    }

    func report(_ progress: JobProgress) {
        lock.lock()
        latestProgress = progress
        let sinks = Array(pacers.values)
        lock.unlock()
        guard !sinks.isEmpty else { return }
        let message = JobEvent.progress(progress).encoded(jobIdentifier: identifier)
        for sink in sinks { sink.sendLatest(message) }
    }

    func complete(_ outcome: FilaFailure, skipped: Int64) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let sinks = Array(pacers.values)
        pacers.removeAll()
        lock.unlock()
        guard !sinks.isEmpty else { return }
        let message = JobEvent.completed(outcome, skipped: skipped).encoded(jobIdentifier: identifier)
        for sink in sinks { sink.finish(message) }
    }

    func snapshot() -> JobSnapshot {
        lock.lock()
        let progress = latestProgress
        lock.unlock()
        return JobSnapshot(
            identifier: identifier,
            taskID: taskID,
            kind: kind,
            sources: sources,
            destination: destination,
            status: .running(progress),
        )
    }
}
