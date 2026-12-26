import Darwin
import FilaFileOps
import FilaFormats
import FilaLog
import FilaProtocol
import Foundation

public final class LocalFileService: LocalFileAccess, @unchecked Sendable {
    private let operations = FileOperations(bootstrapRoot: "", trashBase: LocalFileService.processReach.trashBase)
    private let listings = ListingRegistry()
    private let queue = DispatchQueue(label: "wiki.qaq.fila.local", qos: .userInitiated)
    private let jobQueue = DispatchQueue(label: "wiki.qaq.fila.local.jobs", qos: .utility)
    private let searchQueue = DispatchQueue(label: "wiki.qaq.fila.local.search", qos: .userInitiated)
    private struct ActiveJob {
        let taskID: UUID
        let request: JobRequest
        let work: any RunningJob
        var progress: JobProgress?
    }

    private var jobs: [UInt64: ActiveJob] = [:]
    private var nextJobIdentifier: UInt64 = 1
    private let streams: FileEventStreams
    private let ownsStreams: Bool

    public var jobEvents: AsyncStream<JobUpdate> { streams.jobEvents }
    public var searchResults: AsyncStream<SearchUpdate> { streams.searchResults }
    public var onLinkLost: (@Sendable () -> Void)?
    public let reach = LocalFileService.processReach

    public static let processReach: LocalReach = {
        #if targetEnvironment(simulator)
            .container
        #else
            probeReach()
        #endif
    }()

    public convenience init() { self.init(streams: FileEventStreams(), ownsStreams: true) }
    public convenience init(streams: FileEventStreams) { self.init(streams: streams, ownsStreams: false) }

    private init(streams: FileEventStreams, ownsStreams: Bool) {
        self.streams = streams
        self.ownsStreams = ownsStreams
        FilaLog.info("running in-process, reach: \(reach)")
    }

    deinit {
        if ownsStreams { streams.finish() }
    }

    // MARK: - Requests

    public func hello() async throws -> LocalHello {
        LocalHello(protocolVersion: FilaProtocol.version, backend: .local(reach: reach))
    }

    static func probeReach(container: String = NSHomeDirectory()) -> LocalReach {
        let directory = URL(fileURLWithPath: container, isDirectory: true).deletingLastPathComponent()
        guard let handle = opendir(directory.path) else { return .container }
        closedir(handle)
        return .user
    }

    public func closeDirectory(cursor: UInt64) async throws {
        try await run("closeDirectory") { self.listings.close(cursor: cursor) }
    }

    public func list(directory: String, cursor: UInt64) async throws -> DirectoryPage {
        try await run("list \(directory)") {
            let page = try self.listings.page(directory: directory, cursor: cursor)
            return DirectoryPage(entries: page.entries, cursor: page.cursor)
        }
    }

    public func details(of path: String) async throws -> FileDetails {
        try await run("stat \(path)") { try self.operations.details(of: path) }
    }

    public func open(_ path: String, flags: Int32, mode: mode_t) async throws -> Int32 {
        try await run("open \(path)") { try self.operations.open(path, flags: flags, mode: mode) }
    }

    public func create(_ template: NodeTemplate, at path: String, mode: mode_t?) async throws {
        try await run("create \(path)") { try self.operations.create(template, at: path, mode: mode) }
    }

    public func rename(_ source: String, to destination: String, exclusive: Bool, overrideGuard: Bool) async throws {
        try await run("rename \(source) → \(destination)") {
            try self.operations.rename(source, to: destination, exclusive: exclusive, overrideGuard: overrideGuard)
        }
    }

    public func remove(_ path: String, directory: Bool, overrideGuard: Bool) async throws {
        try await run("remove \(path)") {
            try self.operations.removeNode(at: path, directory: directory, overrideGuard: overrideGuard)
        }
    }

    @discardableResult
    public func setAttributes(_ change: AttributeChange, at path: String) async throws -> AttributeOutcome {
        let outcome = try await run("setAttributes \(path)") { try self.operations.setAttributes(change, at: path) }
        if outcome.unchangedSharedFiles > 0 {
            FilaLog.warning("\(outcome.unchangedSharedFiles) hard-linked file(s) beneath \(path) left unchanged")
        }
        return outcome
    }

    public func replaceItem(at target: String, withTemporary temporary: String) async throws {
        try await run("replace \(target)") { try self.operations.replaceItem(at: target, withTemporary: temporary) }
    }

    public func mountPoints() async throws -> [MountPoint] {
        try await run("mountPoints") { try self.operations.mountPoints() }
    }

    public func volumeInfo(for path: String) async throws -> VolumeInfo {
        try await run("volumeInfo \(path)") { try self.operations.volumeInfo(for: path) }
    }

    public func extendedAttribute(_ name: String, at path: String) async throws -> Data {
        try await run("xattr \(name) \(path)") { try self.operations.extendedAttribute(name, at: path) }
    }

    public func startJob(_ job: JobRequest) async throws -> UInt64 {
        try await run("startJob \(job.kind)") {
            let identifier = self.nextJobIdentifier
            self.nextJobIdentifier &+= 1
            let work: any RunningJob = job.kind.isArchive
                ? ArchiveJob(request: job, operations: self.operations)
                : FileJob(request: job, operations: self.operations)
            let taskID = job.taskID ?? UUID()
            self.jobs[identifier] = ActiveJob(taskID: taskID, request: job, work: work, progress: nil)
            FilaLog.info(
                "job \(identifier) \(job.kind) \(job.sources.count) source(s)"
                    + " → \(job.destination ?? "-")"
                    + (job.useTrash ? " trash" : "")
                    + (job.overrideGuard ? " override" : ""),
            )
            let lane = job.kind == .search ? self.searchQueue : self.jobQueue
            lane.async {
                let outcome = work.run { progress in
                    self.queue.async { self.jobs[identifier]?.progress = progress }
                    self.streams.yield(JobUpdate(identifier: identifier, event: .progress(progress)))
                } matches: { batch in
                    self.streams.yield(SearchUpdate(identifier: identifier, batch: batch))
                } note: { line in
                    FilaLog.warning("job \(identifier): \(line)")
                }
                FilaLog.log(FilaLog.level(for: outcome.code), "job \(identifier) \(outcome.path ?? "-") \(FilaLog.describe(outcome))")
                let skipped = work.skippedItems
                self.queue.async {
                    self.jobs[identifier] = nil
                    self.streams.yield(JobUpdate(identifier: identifier, event: .completed(outcome, skipped: skipped)))
                }
            }
            return identifier
        }
    }

    public func cancelJob(_ identifier: UInt64) async throws {
        try await run("cancelJob \(identifier)") { self.jobs[identifier]?.work.cancel() }
    }

    public func listJobs() async throws -> [JobSnapshot] {
        try await run("listJobs") {
            self.jobs.compactMap { identifier, active in
                guard active.request.kind.persistsAcrossDisconnect else { return nil }
                return JobSnapshot(
                    identifier: identifier,
                    taskID: active.taskID,
                    kind: active.request.kind,
                    sources: active.request.sources,
                    destination: active.request.destination,
                    status: .running(active.progress),
                )
            }
        }
    }

    public func setAppForeground(_: Bool) async throws {}

    public func fetchLog(since _: UInt64, level _: FilaLog.Level) async throws -> (records: [FilaLog.Record], dropped: UInt64) {
        ([], 0)
    }

    public func invalidate() {}

    private func run<T>(_ what: String, _ body: @escaping () throws -> T) async throws -> T {
        FilaLog.verbose("→ \(what)")
        do {
            let value: T = try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try body() }) }
            }
            FilaLog.verbose("← \(what) ok")
            return value
        } catch let failure as FilaFailure {
            FilaLog.log(FilaLog.level(for: failure.code), "\(what) \(FilaLog.describe(failure))")
            throw failure
        } catch {
            FilaLog.error("\(what) \(error)")
            throw error
        }
    }
}

private protocol RunningJob: Sendable {
    func run(
        report: @escaping (JobProgress) -> Void,
        matches: @escaping (SearchBatch) -> Void,
        note: @escaping (String) -> Void,
    ) -> FilaFailure
    func cancel()
    var skippedItems: Int64 { get }
}

extension FileJob: RunningJob {}

extension ArchiveJob: RunningJob {
    func run(
        report: @escaping (JobProgress) -> Void,
        matches _: @escaping (SearchBatch) -> Void,
        note: @escaping (String) -> Void,
    ) -> FilaFailure {
        run(report: report, note: note)
    }
}
