import FilaBackendKit
import FilaClient
import FilaLog
import FilaProtocol
import Foundation

extension OperationCenter {
    func transfer(
        _ sources: [FileLocation],
        into destination: FileLocation,
        mode: TransferMode,
        policy: PublishPolicy,
        fileName: String? = nil,
    ) async -> TransferOutcome {
        let local = session.local
        if sources.allSatisfy({ $0.backend == local.id }) {
            return await transfer(localPaths: sources.map { local.absolutePath($0.path) }, into: destination, mode: mode, policy: policy)
        }
        let backends = BackendComposition.fileBackends
        return await run(
            kind: mode == .copy && destination.backend == local.id ? .download : nil,
            names: fileName.map { [$0] } ?? sources.map { $0.path.name ?? "" },
            logged: sources.map { "\($0.backend):\($0.path)" },
            sourceDirectories: [],
            into: destination,
            mode: mode,
            policy: policy,
            fileName: fileName,
        ) { try await Self.source(for: sources, in: backends) }
    }

    /// Downloads to `folder`, a temporary folder the caller removes.
    func fetch(_ sources: [FileLocation], into folder: URL, fileName: String? = nil) async throws {
        guard let service = session.local.service(rootedAt: folder.path) as? any WritableFileService else {
            throw TransferRefusal.destinationNotWritable
        }
        let backends = BackendComposition.fileBackends
        let outcome = await run(
            kind: .download,
            names: sources.map { $0.path.name ?? "" },
            logged: sources.map { "\($0.backend):\($0.path)" },
            sourceDirectories: [],
            into: FileLocation(backend: BackendID("local-directory"), path: .root),
            temporaryService: service,
            mode: .copy,
            policy: .failIfExists,
            fileName: fileName,
        ) { try await Self.source(for: sources, in: backends) }
        if let failure = outcome.failure { throw outcome.wasCancelled ? CancellationError() : failure }
    }

    func transfer(
        localPaths: [String],
        into destination: FileLocation,
        mode: TransferMode,
        policy: PublishPolicy,
    ) async -> TransferOutcome {
        let parents = Set(localPaths.map { ($0 as NSString).deletingLastPathComponent })
        let root = Self.commonDirectory(of: parents)
        let prefix = root == "/" ? 0 : root.count
        let paths = localPaths.compactMap { try? ServicePath(String($0.dropFirst(prefix))) }
        guard !paths.isEmpty, paths.count == localPaths.count else {
            return Self.failed(TransferRefusal.nothingToTransfer)
        }
        let service = session.local.service(rootedAt: root)
        return await run(
            names: localPaths.map { ($0 as NSString).lastPathComponent },
            logged: localPaths,
            sourceDirectories: Array(parents),
            into: destination,
            mode: mode,
            policy: policy,
        ) {
            // Distinct backend ID so outcome hints relative to `root` do not hit the local backend.
            TransferSource(backend: BackendID("local-paths"), service: service, paths: paths)
        }
    }

    private static func failed(_ error: Error) -> TransferOutcome {
        TransferOutcome(failure: error, affected: [], publishedFiles: 0)
    }

    private static func commonDirectory(of directories: Set<String>) -> String {
        let split = directories.map { $0.split(separator: "/") }
        guard var common = split.first else { return "/" }
        for components in split.dropFirst() {
            common = Array(zip(common, components).prefix { $0 == $1 }.map(\.0))
        }
        return "/" + common.joined(separator: "/")
    }

    private func run(
        kind: Kind? = nil,
        names: [String],
        logged: [String],
        sourceDirectories: [String],
        into destination: FileLocation,
        temporaryService: (any WritableFileService)? = nil,
        mode: TransferMode,
        policy: PublishPolicy,
        fileName: String? = nil,
        source: @escaping @Sendable () async throws -> TransferSource,
    ) async -> TransferOutcome {
        let backends = BackendComposition.fileBackends
        let local = session.local
        var affected = sourceDirectories
        if destination.backend == local.id {
            affected.append(local.absolutePath(destination.path))
        }
        let destinationName = temporaryService != nil ? nil : backends.first { $0.id == destination.backend }.map { backend in
            destination.path.isRoot ? backend.root.displayName : backend.root.displayName + "/" + destination.path.description
        } ?? destination.path.description
        let kind = kind ?? (mode == .move ? .move : .copy)
        let box = OutcomeBox()

        let verdict: FilaFailure = await withTaskCancellationHandler { await withCheckedContinuation { continuation in
            box.operation = run(
                kind: kind,
                title: kind.runningTitle,
                subtitle: Self.describe(names, destination: destinationName),
                logSubject: Self.describeForLog(logged, destination: "\(destination.backend):\(destination.path)"),
                affected: Array(Set(affected)),
                feedback: .silent,
                whenFinished: { continuation.resume(returning: $0) },
            ) { report in
                let relay = ProgressRelay(report)
                let outcome = await Self.execute(
                    source,
                    into: destination,
                    temporaryService: temporaryService,
                    mode: mode,
                    policy: policy,
                    fileName: fileName,
                    backends: backends,
                    session: self.session,
                ) { progress in
                    relay.post(JobProgress(
                        bytesDone: progress.bytesDone,
                        bytesTotal: progress.planning ? 0 : progress.bytesTotal,
                        itemsDone: progress.itemsDone,
                        itemsTotal: progress.itemsTotal,
                        currentPath: progress.currentName,
                    ))
                }
                box.outcome = outcome
                for location in outcome.affected {
                    backends.first { $0.id == location.backend }?.invalidate([location.path])
                }
                if let failure = outcome.failure { throw failure }
            }
        } } onCancel: {
            Task { @MainActor [weak self] in
                if let operation = self?.operations.first(where: { $0.id == box.operation }) {
                    self?.cancel(operation)
                }
            }
        }
        return box.outcome ?? Self.failed(verdict)
    }

    private static func source(for sources: [FileLocation], in backends: [any FileBackend]) async throws -> TransferSource {
        let ids = Set(sources.map(\.backend))
        guard ids.count == 1, let id = ids.first,
              let backend = backends.first(where: { $0.id == id })
        else { throw TransferRefusal.nothingToTransfer }
        return try await TransferSource(backend: id, service: backend.fileService(), paths: sources.map(\.path))
    }

    private static func execute(
        _ makeSource: () async throws -> TransferSource,
        into destination: FileLocation,
        temporaryService: (any WritableFileService)?,
        mode: TransferMode,
        policy: PublishPolicy,
        fileName: String?,
        backends: [any FileBackend],
        session: FileSession,
        progress: @escaping @Sendable (TransferProgressReport) -> Void,
    ) async -> TransferOutcome {
        let destinationService: any WritableFileService
        do {
            if let temporaryService {
                destinationService = temporaryService
            } else {
                guard let destinationBackend = backends.first(where: { $0.id == destination.backend }) else {
                    return failed(TransferRefusal.nothingToTransfer)
                }
                guard let writable = try await destinationBackend.fileService() as? any WritableFileService else {
                    return failed(TransferRefusal.destinationNotWritable)
                }
                destinationService = writable
            }
            let source = try await makeSource()
            let staging = try await session.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: staging) }
            let request = TransferRequest(
                source: source,
                destination: TransferDestination(backend: destination.backend, service: destinationService, directory: destination.path),
                mode: mode,
                policy: policy,
                fileName: fileName,
            )
            return await FileTransfer.run(request, staging: staging, progress: progress)
        } catch {
            return failed(error)
        }
    }

    static func failedPath(_ failure: Error) -> String? {
        switch failure {
        case let refusal as TransferRefusal:
            switch refusal {
            case let .sameLocation(path), let .insideSource(path), let .sizeMismatch(path, _, _): path.description
            default: nil
            }
        case let write as WriteFailure:
            switch write {
            case let .alreadyExists(path), let .notFound(path), let .notEmpty(path), let .publicationUnknown(path):
                path.description
            }
        case let shortfall as TransferShortfall:
            (shortfall.uncertain.first ?? shortfall.retained.first ?? shortfall.skipped.first)?.description
        default:
            nil
        }
    }

    private final class OutcomeBox: @unchecked Sendable {
        var operation: UUID?
        var outcome: TransferOutcome?
    }

    // Coalesces background progress reports into at most one pending MainActor hop.
    private final class ProgressRelay: @unchecked Sendable {
        private let lock = NSLock()
        private let report: @MainActor (JobProgress) -> Void
        private var latest: JobProgress?
        private var scheduled = false

        init(_ report: @escaping @MainActor (JobProgress) -> Void) { self.report = report }

        func post(_ progress: JobProgress) {
            lock.lock()
            latest = progress
            let schedule = !scheduled
            scheduled = true
            lock.unlock()
            guard schedule else { return }
            Task { @MainActor [self] in
                if let value = take() { report(value) }
            }
        }

        private func take() -> JobProgress? {
            lock.lock()
            defer { lock.unlock() }
            let value = latest
            latest = nil
            scheduled = false
            return value
        }
    }
}
