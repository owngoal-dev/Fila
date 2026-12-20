import Foundation

public enum FilaJobKind: UInt64, Sendable, Codable {
    case copy = 1
    case move = 2
    case delete = 3
    case search = 4
    case compress = 5
    case extract = 6
    case restore = 7

    public var isArchive: Bool { self == .compress || self == .extract }

    public var persistsAcrossDisconnect: Bool {
        switch self {
        case .copy, .move, .compress, .extract: true
        case .delete, .search, .restore: false
        }
    }
}

public struct JobNotification: Sendable, Hashable, Codable {
    public var completedTitle: String
    public var skippedTitle: String
    public var failedTitle: String
    public var subject: String

    public init(
        completedTitle: String,
        skippedTitle: String,
        failedTitle: String,
        subject: String
    ) {
        self.completedTitle = completedTitle
        self.skippedTitle = skippedTitle
        self.failedTitle = failedTitle
        self.subject = subject
    }
}

public struct JobRequest: Sendable, Hashable, Codable {
    public var kind: FilaJobKind
    public var sources: [String]
    public var destination: String?
    public var useTrash: Bool
    public var trashID: UUID?
    public var taskID: UUID?
    public var overwrite: Bool
    public var overrideGuard: Bool
    public var query: SearchQuery?
    public var archive: ArchiveOptions?
    public var notification: JobNotification?

    public init(
        kind: FilaJobKind,
        sources: [String],
        destination: String? = nil,
        useTrash: Bool = false,
        trashID: UUID? = nil,
        taskID: UUID? = nil,
        overwrite: Bool = false,
        overrideGuard: Bool = false,
        query: SearchQuery? = nil,
        archive: ArchiveOptions? = nil,
        notification: JobNotification? = nil
    ) {
        self.kind = kind
        self.sources = sources
        self.destination = destination
        self.useTrash = useTrash
        self.trashID = trashID
        self.taskID = taskID
        self.overwrite = overwrite
        self.overrideGuard = overrideGuard
        self.query = query
        self.archive = archive
        self.notification = notification
    }
}

public enum JobStatus: Sendable, Hashable, Codable {
    case running(JobProgress?)
    case completed(FilaFailure, skipped: Int64)
}

public struct JobSnapshot: Sendable, Hashable, Codable {
    public var identifier: UInt64
    public var taskID: UUID
    public var kind: FilaJobKind
    public var sources: [String]
    public var destination: String?
    public var status: JobStatus

    public init(
        identifier: UInt64,
        taskID: UUID,
        kind: FilaJobKind,
        sources: [String],
        destination: String? = nil,
        status: JobStatus,
    ) {
        self.identifier = identifier
        self.taskID = taskID
        self.kind = kind
        self.sources = sources
        self.destination = destination
        self.status = status
    }
}

public enum JobEvent: Sendable, Hashable {
    case progress(JobProgress)
    case completed(FilaFailure, skipped: Int64)

    public var isFinal: Bool {
        if case .completed = self { return true }
        return false
    }
}

public struct JobProgress: Sendable, Hashable, Codable {
    public var bytesDone: Int64
    public var bytesTotal: Int64
    public var itemsDone: Int64
    public var itemsTotal: Int64
    public var currentPath: String

    public init(bytesDone: Int64, bytesTotal: Int64, itemsDone: Int64, itemsTotal: Int64, currentPath: String) {
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.itemsDone = itemsDone
        self.itemsTotal = itemsTotal
        self.currentPath = currentPath
    }

    public var fraction: Double? {
        if bytesTotal > 0 { return min(1, Double(bytesDone) / Double(bytesTotal)) }
        guard itemsTotal > 0 else { return nil }
        return min(1, Double(itemsDone) / Double(itemsTotal))
    }
}
