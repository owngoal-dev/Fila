import Foundation

public enum FilaProtocol {
    public static let version: UInt64 = 1
    public static let serviceName = "wiki.qaq.fila.service"
    public static let clientEntitlement = "wiki.qaq.fila.client"
    public static let clientPaths = ["/Applications/Fila.app/Fila"]
    public static let directoryPageEntryCount = 512
    public static let concurrentListingsPerPeer = 8
    public static let listingIdleTimeoutSeconds = 30.0
    public static let maximumMessageByteCount = 2 * 1024 * 1024
    public static let maximumExtendedAttributeByteCount = 256 * 1024
    public static let searchBatchMatchCount = 64
    public static let searchResultLimit = 10000
    public static let searchDepthLimit = 64
    public static let terminalSessionsPerPeer = 8
    public static let terminalHangupGraceSeconds = 2.0
}

public enum FilaOperation: UInt64, Sendable, CaseIterable {
    case hello = 1
    case listDirectory = 2
    case statPath = 3
    case openPath = 4
    case createNode = 5
    case rename = 6
    case setAttributes = 7
    case startJob = 8
    case cancelJob = 9
    case goodbye = 10
    case replaceItem = 11
    case volumeInfo = 12
    case readExtendedAttribute = 13
    case jobEvent = 14
    case searchResult = 15
    case fetchLog = 16
    case openTerminal = 17
    case closeTerminal = 18
    case mountPoints = 19
    case closeDirectory = 20
    case removeNode = 21
    case listJobs = 22
    case setAppForeground = 23
}

public extension FilaOperation {
    var name: String {
        switch self {
        case .hello: "hello"
        case .listDirectory: "list"
        case .closeDirectory: "closeDirectory"
        case .statPath: "stat"
        case .openPath: "open"
        case .createNode: "create"
        case .rename: "rename"
        case .setAttributes: "setattr"
        case .startJob: "startJob"
        case .cancelJob: "cancelJob"
        case .goodbye: "goodbye"
        case .replaceItem: "replace"
        case .volumeInfo: "volume"
        case .readExtendedAttribute: "getxattr"
        case .jobEvent: "jobEvent"
        case .searchResult: "searchResult"
        case .fetchLog: "fetchLog"
        case .openTerminal: "openTerminal"
        case .closeTerminal: "closeTerminal"
        case .mountPoints: "mountPoints"
        case .removeNode: "remove"
        case .listJobs: "listJobs"
        case .setAppForeground: "setAppForeground"
        }
    }
}

/// Closed enum instead of an arbitrary uid so an untrusted client cannot ask for arbitrary accounts.
public enum TerminalUser: Int64, Sendable, CaseIterable {
    case root = 0
    case mobile = 1

    public static let mobileName = "mobile"
}

public enum FilaReplyCode: Int64, Sendable, Codable {
    case success = 0
    case invalidRequest = 1
    case notPermitted = 2
    case protectedPath = 3
    case notFound = 4
    case operationFailed = 5
    case cancelled = 6
    case wrongPassword = 7

    public var name: String {
        switch self {
        case .success: "ok"
        case .invalidRequest: "invalid"
        case .notPermitted: "refused"
        case .protectedPath: "guard"
        case .notFound: "missing"
        case .wrongPassword: "password"
        case .operationFailed: "failed"
        case .cancelled: "cancelled"
        }
    }
}

public enum FilaFailureReason: String, Sendable, Codable, CaseIterable {
    case sameLocation
    case sameItem
    case insideSource
    case overlappingSources
    case conflictingNames
    case differentItemKinds
}

public struct FilaFailure: Error, Sendable, Hashable, Codable {
    public var code: FilaReplyCode
    public var systemError: Int32
    public var path: String?
    public var reason: FilaFailureReason?

    public init(code: FilaReplyCode, systemError: Int32 = 0, path: String? = nil, reason: FilaFailureReason? = nil) {
        self.code = code
        self.systemError = systemError
        self.path = path
        self.reason = reason
    }

    public var systemErrorDescription: String? {
        guard systemError != 0 else { return nil }
        return String(cString: strerror(systemError))
    }
}

public enum FilaWireKey {
    public static let version = "v"
    public static let operation = "op"
    public static let code = "code"
    public static let errno = "errno"
    public static let failureReason = "failureReason"
    public static let path = "path"
    public static let destination = "dst"
    public static let sources = "srcs"
    public static let cursor = "cursor"
    public static let entries = "entries"
    public static let descriptor = "fd"
    public static let openFlags = "oflag"
    public static let mode = "mode"
    public static let jobKind = "job"
    public static let jobIdentifier = "jobid"
    public static let taskID = "tid"
    public static let jobs = "jobs"
    public static let jobPhase = "phase"
    public static let bytesDone = "done"
    public static let bytesTotal = "total"
    public static let itemsDone = "idone"
    public static let itemsTotal = "itotal"
    public static let skippedItems = "nskip"
    public static let installRoot = "root"
    public static let overrideGuard = "override"
    public static let details = "details"
    public static let volume = "vol"
    public static let mounts = "mounts"
    public static let attributeName = "aname"
    public static let attributeValue = "avalue"
    public static let attributes = "attrs"
    public static let unchangedSharedFiles = "nshared"
    public static let nodeKind = "nkind"
    public static let linkTarget = "ltarget"
    public static let useTrash = "trash"
    public static let trashID = "trashID"
    public static let overwrite = "clobber"
    public static let recursive = "recursive"
    public static let exclusive = "excl"
    public static let removeDirectory = "rmdir"
    public static let matches = "hits"
    public static let searchLimits = "slim"
    public static let searchText = "qtext"
    public static let searchCaseSensitive = "qcase"
    public static let searchHidden = "qhidden"
    public static let searchGlob = "qglob"
    public static let archiveFormat = "aformat"
    public static let zipCompression = "azip"
    public static let zipEncryption = "aenc"
    public static let archivePassword = "apass"
    public static let archiveMembers = "amembers"
    public static let archiveOrganizeExtraction = "aorganize"
    public static let memberIndex = "i"
    public static let memberPath = "p"
    public static let logCursor = "lseq"
    public static let logLevel = "llvl"
    public static let logRecords = "lrec"
    public static let logDropped = "ldrop"
    public static let logInstance = "linst"
    public static let terminalIdentifier = "term"
    public static let terminalExited = "termExited"
    public static let terminalOwner = "termOwner"
    public static let columns = "cols"
    public static let rows = "rows"
    public static let workingDirectory = "cwd"
    public static let userIdentifier = "uid"
    public static let terminalUser = "tuser"
    public static let package = "pkg"
    public static let redirectsScriptInterpreter = "shebang"
    public static let appForeground = "foreground"
    public static let notificationCompletedTitle = "ntDone"
    public static let notificationSkippedTitle = "ntSkip"
    public static let notificationFailedTitle = "ntFail"
    public static let notificationSubject = "ntSubj"
}
