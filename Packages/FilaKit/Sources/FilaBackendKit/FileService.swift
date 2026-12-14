import Foundation

public struct ServicePath: Hashable, Sendable, Codable, CustomStringConvertible {
    public let components: [String]
    public static let root = ServicePath()

    private init() { components = [] }

    public init(components: [String]) throws {
        for component in components { try ServicePath.validate(component) }
        self.components = components
    }

    public init(_ string: String) throws {
        // Split on raw UTF-8 '/' so '/' + combining mark is not treated as one Character.
        var pieces = string.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        if pieces.first == "" { pieces.removeFirst() }
        if pieces.last == "" { pieces.removeLast() }
        try self.init(components: pieces)
    }

    public var isRoot: Bool { components.isEmpty }
    public var name: String? { components.last }

    public var parent: ServicePath? {
        guard !isRoot else { return nil }
        return ServicePath(unchecked: Array(components.dropLast()))
    }

    public func appending(_ component: String) throws -> ServicePath {
        try ServicePath.validate(component)
        return ServicePath(unchecked: components + [component])
    }

    public func appending(_ path: ServicePath) -> ServicePath {
        ServicePath(unchecked: components + path.components)
    }

    public var description: String { components.joined(separator: "/") }

    private init(unchecked components: [String]) {
        self.components = components
    }

    private static func validate(_ component: String) throws {
        guard !component.isEmpty else { throw ServicePathError.emptyComponent }
        guard component != ".", component != ".." else { throw ServicePathError.relativeComponent(component) }
        guard !component.utf8.contains(UInt8(ascii: "/")) else { throw ServicePathError.separatorInComponent(component) }
        guard !component.utf8.contains(0) else { throw ServicePathError.nulInComponent }
    }

    public init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

public enum ServicePathError: Error, Equatable, CustomStringConvertible {
    case emptyComponent
    case relativeComponent(String)
    case separatorInComponent(String)
    case nulInComponent

    public var description: String {
        switch self {
        case .emptyComponent: "empty path component"
        case let .relativeComponent(name): "path component \"\(name)\" is not a name"
        case let .separatorInComponent(name): "path component \"\(name)\" contains a separator"
        case .nulInComponent: "path component contains NUL"
        }
    }
}

public struct FileLocation: Hashable, Sendable, Codable {
    public let backend: BackendID
    public let path: ServicePath

    public init(backend: BackendID, path: ServicePath) {
        self.backend = backend
        self.path = path
    }
}

public struct FileEntry: Hashable, Sendable {
    public enum Kind: Sendable, Hashable {
        case file
        case directory
        case symbolicLink(resolved: ResolvedKind?)
        case other

        public enum ResolvedKind: Sendable, Hashable {
            case file, directory, other
        }
    }

    public let name: String
    public let kind: Kind
    public let size: Int64?
    public let modified: Date?
    public let isHidden: Bool

    public init(name: String, kind: Kind, size: Int64?, modified: Date?, isHidden: Bool) {
        self.name = name
        self.kind = kind
        self.size = size
        self.modified = modified
        self.isHidden = isHidden
    }

    public var entersDirectory: Bool {
        switch kind {
        case .directory, .symbolicLink(resolved: .directory): true
        default: false
        }
    }
}

public struct TransferProgress: Sendable, Equatable {
    public let completed: Int64
    public let expected: Int64?

    public init(completed: Int64, expected: Int64?) {
        self.completed = completed
        self.expected = expected
    }
}

public struct FileListing: AsyncSequence, Sendable {
    public typealias Element = [FileEntry]

    public struct Source: Sendable {
        public let next: @Sendable () async throws -> [FileEntry]?
        public let close: @Sendable () async -> Void

        public init(
            next: @escaping @Sendable () async throws -> [FileEntry]?,
            close: @escaping @Sendable () async -> Void,
        ) {
            self.next = next
            self.close = close
        }
    }

    private let open: @Sendable () -> Source

    public init(open: @escaping @Sendable () -> Source) {
        self.open = open
    }

    public init(entries: [FileEntry]) {
        self.init {
            let box = ConsumedOnce(entries)
            return Source(next: { box.take() }, close: {})
        }
    }

    public func makeAsyncIterator() -> Iterator { Iterator(source: open()) }

    public final class Iterator: AsyncIteratorProtocol, @unchecked Sendable {
        private let source: Source
        private var finished = false

        init(source: Source) { self.source = source }

        public func next() async throws -> [FileEntry]? {
            guard !finished else { return nil }
            do {
                try Task.checkCancellation()
                if let batch = try await source.next() { return batch }
                await finish()
                return nil
            } catch {
                await finish()
                throw error
            }
        }

        private func finish() async {
            guard !finished else { return }
            finished = true
            await source.close()
        }

        deinit {
            guard !finished else { return }
            let release = source.close
            Task { await release() }
        }
    }

    private final class ConsumedOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [FileEntry]?
        init(_ entries: [FileEntry]) { self.entries = entries }

        func take() -> [FileEntry]? {
            lock.lock(); defer { lock.unlock(); entries = nil }
            return entries
        }
    }
}

public protocol FileService: AnyObject, Sendable {
    func list(_ directory: ServicePath) async throws -> FileListing
    func details(_ path: ServicePath) async throws -> FileEntry
    func copyContents(of path: ServicePath, to descriptor: Int32, progress: @escaping @Sendable (TransferProgress) -> Void) async throws
    func changes(in directory: ServicePath) async throws -> AsyncThrowingStream<Void, Error>
}

@MainActor
public protocol FileBackend: Backend {
    func fileService() async throws -> any FileService
    func setFavorite(_ path: ServicePath, included: Bool) throws
    func recordVisit(_ path: ServicePath) throws
    func forgetVisit(_ path: ServicePath) throws
    func setRecordsVisits(_ enabled: Bool) throws
    func setObservationPaused(_ paused: Bool)
    func invalidate(_ directories: [ServicePath])
}
