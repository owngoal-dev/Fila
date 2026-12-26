import Darwin
import Foundation

public enum TransferMode: Sendable, Equatable {
    case copy
    case move
}

public extension Notification.Name {
    static let filaClipboardChanged = Notification.Name("wiki.qaq.fila.clipboard")
}

public struct TransferSource: Sendable {
    public let backend: BackendID
    public let service: any FileService
    public let paths: [ServicePath]

    public init(backend: BackendID, service: any FileService, paths: [ServicePath]) {
        self.backend = backend
        self.service = service
        self.paths = paths
    }
}

public struct TransferDestination: Sendable {
    public let backend: BackendID
    public let service: any WritableFileService
    public let directory: ServicePath

    public init(backend: BackendID, service: any WritableFileService, directory: ServicePath) {
        self.backend = backend
        self.service = service
        self.directory = directory
    }
}

public struct TransferRequest: Sendable {
    public let source: TransferSource
    public let destination: TransferDestination
    public let mode: TransferMode
    public let policy: PublishPolicy
    /// Set to copy a single file under this name, following it if it is a link.
    public let fileName: String?

    public init(source: TransferSource, destination: TransferDestination, mode: TransferMode, policy: PublishPolicy, fileName: String? = nil) {
        self.source = source
        self.destination = destination
        self.mode = mode
        self.policy = policy
        self.fileName = fileName
    }

    public var isSameBackend: Bool { source.backend == destination.backend }
}

public struct TransferProgressReport: Sendable, Equatable {
    public var bytesDone: Int64
    public var bytesTotal: Int64
    public var itemsDone: Int64
    public var itemsTotal: Int64
    public var currentName: String
    public var planning: Bool

    public init(bytesDone: Int64, bytesTotal: Int64, itemsDone: Int64, itemsTotal: Int64, currentName: String, planning: Bool) {
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.itemsDone = itemsDone
        self.itemsTotal = itemsTotal
        self.currentName = currentName
        self.planning = planning
    }
}

public enum TransferRefusal: Error, Sendable, Equatable {
    case nothingToTransfer
    case conflictingNames(String)
    case sameLocation(ServicePath)
    case insideSource(ServicePath)
    case sourceNotWritable
    case destinationNotWritable
    case insufficientStagingSpace(needed: Int64, available: Int64)
    case sizeMismatch(ServicePath, expected: Int64, found: Int64)
}

public struct TransferShortfall: Error, Sendable, Equatable {
    public var skipped: [ServicePath] = []
    public var retained: [ServicePath] = []
    public var uncertain: [ServicePath] = []

    public init(skipped: [ServicePath] = [], retained: [ServicePath] = [], uncertain: [ServicePath] = []) {
        self.skipped = skipped
        self.retained = retained
        self.uncertain = uncertain
    }

    public var isEmpty: Bool { skipped.isEmpty && retained.isEmpty && uncertain.isEmpty }
}

public struct TransferOutcome: Sendable {
    public let failure: Error?
    public let affected: [FileLocation]
    public let publishedFiles: Int

    public init(failure: Error?, affected: [FileLocation], publishedFiles: Int) {
        self.failure = failure
        self.affected = affected
        self.publishedFiles = publishedFiles
    }

    public var succeeded: Bool { failure == nil }
    public var wasCancelled: Bool { failure is CancellationError }
}

public enum FileTransfer {
    public static func run(
        _ request: TransferRequest,
        staging: URL,
        progress: @escaping @Sendable (TransferProgressReport) -> Void,
    ) async -> TransferOutcome {
        await Run(request: request, staging: staging, progress: progress).execute()
    }
}

private enum Step {
    case directory(source: ServicePath, target: ServicePath)
    case file(source: ServicePath, target: ServicePath, size: Int64, modified: Date?)

    var source: ServicePath {
        switch self {
        case let .directory(source, _), let .file(source, _, _, _): source
        }
    }
}

private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private let report: @Sendable (TransferProgressReport) -> Void
    private var bytesDone: Int64 = 0
    private var bytesTotal: Int64 = 0
    private var itemsDone: Int64 = 0
    private var itemsTotal: Int64 = 0
    private var currentName = ""
    private var planning = true
    private let legs: Int64

    /// `legs` is how many times each byte is carried; reports count it once.
    init(legs: Int64, report: @escaping @Sendable (TransferProgressReport) -> Void) {
        self.legs = legs
        self.report = report
    }

    func addPlanned(items: Int64, bytes: Int64) {
        lock.lock()
        itemsTotal += items
        bytesTotal += bytes
        lock.unlock()
    }

    func startCarrying() { mutateAndEmit { planning = false } }
    func itemFinished(name: String) { mutateAndEmit { itemsDone += 1; currentName = name } }
    func beginItem(name: String) { mutateAndEmit { currentName = name } }

    func addBytes(_ delta: Int64) {
        guard delta > 0 else { return }
        mutateAndEmit { bytesDone += delta }
    }

    private func mutateAndEmit(_ body: () -> Void) {
        lock.lock()
        body()
        let snapshot = TransferProgressReport(
            bytesDone: bytesDone / legs, bytesTotal: bytesTotal,
            itemsDone: itemsDone, itemsTotal: itemsTotal,
            currentName: currentName, planning: planning,
        )
        lock.unlock()
        report(snapshot)
    }

    func legCounter() -> @Sendable (TransferProgress) -> Void {
        let last = Atomic()
        return { [weak self] progress in
            let delta = progress.completed - last.swap(progress.completed)
            self?.addBytes(delta)
        }
    }

    private final class Atomic: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        func swap(_ new: Int64) -> Int64 {
            lock.lock(); defer { lock.unlock() }
            let old = value
            value = new
            return old
        }
    }
}

private final class Run {
    private let request: TransferRequest
    private let staging: URL
    private let meter: Meter
    /// Neither end is on this device, so every byte is downloaded and then uploaded.
    private let relays: Bool

    private var steps: [Step] = []
    private var shortfall = TransferShortfall()
    private var copied: [Step] = []
    private var sourceDirectories: [ServicePath] = []
    private var publishedFiles = 0
    private var touchedSourceDirectories: Set<ServicePath> = []

    init(request: TransferRequest, staging: URL, progress: @escaping @Sendable (TransferProgressReport) -> Void) {
        self.request = request
        self.staging = staging
        relays = !(request.source.service is any DescriptorFileService) && !(request.destination.service is any DescriptorFileService)
        meter = Meter(legs: relays ? 2 : 1, report: progress)
    }

    func execute() async -> TransferOutcome {
        do {
            try refuseEarly()
            if request.isSameBackend, request.mode == .move {
                try await renameInPlace()
            } else {
                try await plan()
                meter.startCarrying()
                try await carry()
                if request.mode == .move {
                    try await cleanUpSource()
                }
            }
            return outcome(shortfall.isEmpty ? nil : shortfall)
        } catch {
            return outcome(error)
        }
    }

    private func refuseEarly() throws {
        let source = request.source
        guard !source.paths.isEmpty else { throw TransferRefusal.nothingToTransfer }
        var names: Set<String> = []
        for path in source.paths {
            guard let name = path.name else { throw TransferRefusal.nothingToTransfer }
            guard names.insert(name).inserted else { throw TransferRefusal.conflictingNames(name) }
            guard request.isSameBackend else { continue }
            let destination = request.destination.directory
            if path.parent == destination { throw TransferRefusal.sameLocation(path) }
            if destination == path || destination.components.starts(with: path.components) {
                throw TransferRefusal.insideSource(path)
            }
        }
        if request.mode == .move, !(source.service is any WritableFileService) {
            throw TransferRefusal.sourceNotWritable
        }
    }

    private func renameInPlace() async throws {
        let destination = request.destination
        meter.addPlanned(items: Int64(request.source.paths.count), bytes: 0)
        meter.startCarrying()
        for path in request.source.paths {
            try Task.checkCancellation()
            let name = path.name ?? ""
            meter.beginItem(name: name)
            try await destination.service.move(path, to: destination.directory.appending(name), policy: request.policy)
            if let parent = path.parent { touchedSourceDirectories.insert(parent) }
            publishedFiles += 1
            meter.itemFinished(name: name)
        }
    }

    private func plan() async throws {
        let source = request.source.service
        for root in request.source.paths {
            try Task.checkCancellation()
            let target = try request.destination.directory.appending(request.fileName ?? root.name ?? "")
            let entry = try await source.details(root)
            if isCarried(entry.kind) {
                append(.file(source: root, target: target, size: entry.size ?? 0, modified: entry.modified))
            } else if entry.kind == .directory {
                append(.directory(source: root, target: target))
                try await walk(root, into: target)
            } else {
                shortfall.skipped.append(root)
            }
        }
        guard !steps.isEmpty else { throw shortfall }
    }

    private func isCarried(_ kind: FileEntry.Kind) -> Bool {
        kind == .file || request.fileName != nil && kind == .symbolicLink(resolved: .file)
    }

    private func walk(_ directory: ServicePath, into target: ServicePath) async throws {
        var pending: [(ServicePath, ServicePath)] = [(directory, target)]
        while let (sourceDirectory, targetDirectory) = pending.popLast() {
            var subdirectories: [(ServicePath, ServicePath)] = []
            for try await batch in try await request.source.service.list(sourceDirectory) {
                try Task.checkCancellation()
                for entry in batch {
                    let child = try sourceDirectory.appending(entry.name)
                    let childTarget = try targetDirectory.appending(entry.name)
                    switch entry.kind {
                    case .file:
                        append(.file(source: child, target: childTarget, size: entry.size ?? 0, modified: entry.modified))
                    case .directory:
                        append(.directory(source: child, target: childTarget))
                        subdirectories.append((child, childTarget))
                    case .symbolicLink, .other:
                        shortfall.skipped.append(child)
                    }
                }
            }
            pending.append(contentsOf: subdirectories.reversed())
        }
    }

    private func append(_ step: Step) {
        steps.append(step)
        switch step {
        case let .directory(source, _):
            sourceDirectories.append(source)
            meter.addPlanned(items: 1, bytes: 0)
        case let .file(_, _, size, _):
            meter.addPlanned(items: 1, bytes: size)
            meter.beginItem(name: step.source.name ?? "")
        }
    }

    private func carry() async throws {
        let destination = request.destination.service
        for step in steps {
            try Task.checkCancellation()
            let name = step.source.name ?? ""
            meter.beginItem(name: name)
            switch step {
            case let .directory(_, target):
                do {
                    try await destination.createDirectory(target)
                } catch let WriteFailure.alreadyExists(path) where request.policy == .replace {
                    // Never fill a symlinked directory: only a real directory may be merged.
                    let existing = try await destination.details(path)
                    guard existing.kind == .directory else { throw WriteFailure.alreadyExists(path) }
                }
            case let .file(source, target, size, _):
                let published: Int64
                do {
                    published = try await carryFile(source, to: target, size: size)
                } catch let WriteFailure.publicationUnknown(path) {
                    shortfall.uncertain.append(path)
                    throw shortfall
                }
                publishedFiles += 1
                if published == size {
                    copied.append(step)
                } else if request.mode == .move {
                    shortfall.retained.append(source)
                }
            }
            meter.itemFinished(name: name)
        }
    }

    private func carryFile(_ source: ServicePath, to target: ServicePath, size: Int64) async throws -> Int64 {
        let descriptor: Int32
        var stagingFile: URL?
        if let direct = request.source.service as? any DescriptorFileService {
            descriptor = try await direct.openForReading(source)
        } else {
            let file = staging.appendingPathComponent(UUID().uuidString)
            try checkStagingSpace(for: size)
            descriptor = try Self.openStaging(file)
            stagingFile = file
            do {
                try await request.source.service.copyContents(of: source, to: descriptor, progress: meter.legCounter())
                guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw StagingFailure(code: errno, path: file.path) }
            } catch {
                close(descriptor)
                unlink(file.path)
                throw error
            }
        }
        defer {
            close(descriptor)
            if let stagingFile { unlink(stagingFile.path) }
        }
        // A staged file bound for this device was already counted while it downloaded.
        let countsWrite = stagingFile == nil || relays
        let count = meter.legCounter()
        try await request.destination.service.writeFile(from: descriptor, size: size, to: target, policy: request.policy) {
            if countsWrite { count($0) }
        }
        let published = try await request.destination.service.details(target)
        guard let found = published.size, found != size else { return size }
        let current = try? await request.source.service.details(source)
        // A followed link reports its own size, not its file's.
        guard let current, isCarried(current.kind), current.size == found || current.kind != .file else {
            throw TransferRefusal.sizeMismatch(target, expected: size, found: found)
        }
        return found
    }

    private func checkStagingSpace(for size: Int64) throws {
        guard size > 0 else { return }
        var stats = statfs()
        guard statfs(staging.path, &stats) == 0 else { return }
        let available = Int64(stats.f_bavail) * Int64(stats.f_bsize)
        guard available >= size else {
            throw TransferRefusal.insufficientStagingSpace(needed: size, available: available)
        }
    }

    private static func openStaging(_ url: URL) throws -> Int32 {
        let descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw StagingFailure(code: errno, path: url.path) }
        return descriptor
    }

    private func cleanUpSource() async throws {
        guard let writable = request.source.service as? any WritableFileService else {
            shortfall.retained.append(contentsOf: copied.map(\.source))
            return
        }
        for step in copied {
            try Task.checkCancellation()
            guard case let .file(source, _, size, modified) = step else { continue }
            do {
                let current = try await request.source.service.details(source)
                guard current.kind == .file, current.size == size, current.modified == modified else {
                    shortfall.retained.append(source)
                    continue
                }
                try await writable.removeFile(source)
                if let parent = source.parent { touchedSourceDirectories.insert(parent) }
            } catch {
                shortfall.retained.append(source)
            }
        }
        var blocked: Set<ServicePath> = []
        for directory in sourceDirectories.reversed() {
            try Task.checkCancellation()
            let parent = directory.parent
            guard !blocked.contains(directory) else {
                shortfall.retained.append(directory)
                if let parent { blocked.insert(parent) }
                continue
            }
            do {
                try await writable.removeEmptyDirectory(directory)
                if let parent { touchedSourceDirectories.insert(parent) }
            } catch {
                shortfall.retained.append(directory)
                if let parent { blocked.insert(parent) }
            }
        }
    }

    private func outcome(_ failure: Error?) -> TransferOutcome {
        var directories = touchedSourceDirectories
        for path in request.source.paths {
            if let parent = path.parent { directories.insert(parent) }
        }
        let destinationLocation = FileLocation(backend: request.destination.backend, path: request.destination.directory)
        let sourceLocations = directories.map { FileLocation(backend: request.source.backend, path: $0) }
        return TransferOutcome(
            failure: failure,
            affected: [destinationLocation] + sourceLocations.filter { $0 != destinationLocation },
            publishedFiles: publishedFiles,
        )
    }
}

public struct StagingFailure: Error, Sendable, Equatable, LocalizedError {
    public let code: Int32
    public let path: String

    public init(code: Int32, path: String) {
        self.code = code
        self.path = path
    }

    public var errorDescription: String? {
        String(localized: "The file could not be saved on this device. Try again.")
    }
}
