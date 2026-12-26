import Darwin
import FilaLog
import FilaProtocol
import Foundation

public enum LocalBackend: Sendable, Equatable {
    case daemon(installRoot: String)
    case local(reach: LocalReach)
}

public enum LocalReach: Sendable, Equatable {
    case container
    case user

    /// The folder that holds the trash without `filad`: `/private/var` and a container's top level refuse new items.
    public var trashBase: String {
        switch self {
        case .container: Self.documentsDirectory
        case .user: "/private/var/mobile"
        }
    }

    static var documentsDirectory: String {
        NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? NSHomeDirectory() + "/Documents"
    }
}

public struct LocalHello: Sendable {
    public let protocolVersion: UInt64
    public let backend: LocalBackend

    public init(protocolVersion: UInt64, backend: LocalBackend) {
        self.protocolVersion = protocolVersion
        self.backend = backend
    }

    public var installRoot: String {
        guard case let .daemon(root) = backend else { return "" }
        return root
    }

    public var isPrivileged: Bool {
        guard case .daemon = backend else { return false }
        return true
    }
}

public struct DirectoryPage: Sendable {
    public let entries: [FileNode]
    public let cursor: UInt64

    public init(entries: [FileNode], cursor: UInt64) {
        self.entries = entries
        self.cursor = cursor
    }

    public var isFinal: Bool { cursor == 0 }
}

public struct JobUpdate: Sendable {
    public let identifier: UInt64
    public let event: JobEvent

    public init(identifier: UInt64, event: JobEvent) {
        self.identifier = identifier
        self.event = event
    }
}

public struct SearchUpdate: Sendable {
    public let identifier: UInt64
    public let batch: SearchBatch

    public init(identifier: UInt64, batch: SearchBatch) {
        self.identifier = identifier
        self.batch = batch
    }
}

public struct FileEventStreams: Sendable {
    public let jobEvents: AsyncStream<JobUpdate>
    public let searchResults: AsyncStream<SearchUpdate>

    private let events: AsyncStream<JobUpdate>.Continuation
    private let matches: AsyncStream<SearchUpdate>.Continuation

    public init() {
        var events: AsyncStream<JobUpdate>.Continuation!
        jobEvents = AsyncStream(bufferingPolicy: .bufferingNewest(256)) { events = $0 }
        self.events = events

        var matches: AsyncStream<SearchUpdate>.Continuation!
        searchResults = AsyncStream(bufferingPolicy: .unbounded) { matches = $0 }
        self.matches = matches
    }

    public func yield(_ update: JobUpdate) { events.yield(update) }
    public func yield(_ update: SearchUpdate) { matches.yield(update) }

    public func finish() {
        events.finish()
        matches.finish()
    }
}

public protocol LocalFileAccess: AnyObject, Sendable {
    var jobEvents: AsyncStream<JobUpdate> { get }
    var searchResults: AsyncStream<SearchUpdate> { get }
    var onLinkLost: (@Sendable () -> Void)? { get set }

    func hello() async throws -> LocalHello
    func list(directory: String, cursor: UInt64) async throws -> DirectoryPage
    func closeDirectory(cursor: UInt64) async throws
    func details(of path: String) async throws -> FileDetails
    /// Caller owns the returned file descriptor and must `close(2)` it.
    func open(_ path: String, flags: Int32, mode: mode_t) async throws -> Int32
    func create(_ template: NodeTemplate, at path: String, mode: mode_t?) async throws
    func rename(_ source: String, to destination: String, exclusive: Bool, overrideGuard: Bool) async throws
    func remove(_ path: String, directory: Bool, overrideGuard: Bool) async throws
    @discardableResult
    func setAttributes(_ change: AttributeChange, at path: String) async throws -> AttributeOutcome
    func replaceItem(at target: String, withTemporary temporary: String) async throws
    func mountPoints() async throws -> [MountPoint]
    func volumeInfo(for path: String) async throws -> VolumeInfo
    func extendedAttribute(_ name: String, at path: String) async throws -> Data
    func startJob(_ job: JobRequest) async throws -> UInt64
    func cancelJob(_ identifier: UInt64) async throws
    func listJobs() async throws -> [JobSnapshot]
    func setAppForeground(_ foreground: Bool) async throws
    func fetchLog(since sequence: UInt64, level: FilaLog.Level) async throws -> (records: [FilaLog.Record], dropped: UInt64)
    func invalidate()
}

public extension LocalFileAccess {
    func list(directory: String) async throws -> DirectoryPage { try await list(directory: directory, cursor: 0) }
    func open(_ path: String, flags: Int32) async throws -> Int32 { try await open(path, flags: flags, mode: 0o644) }
    func create(_ template: NodeTemplate, at path: String) async throws { try await create(template, at: path, mode: nil) }
    func rename(_ source: String, to destination: String, exclusive: Bool = false) async throws {
        try await rename(source, to: destination, exclusive: exclusive, overrideGuard: false)
    }

    func remove(_ path: String, directory: Bool) async throws {
        try await remove(path, directory: directory, overrideGuard: false)
    }

    func setAppForeground(_: Bool) async throws {}
}
