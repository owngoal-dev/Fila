import Foundation

public struct BackendID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

public struct BackendLocation: Hashable, Codable, Sendable {
    public let backend: BackendID
    public let item: String

    public init(backend: BackendID, item: String) {
        self.backend = backend
        self.item = item
    }

    public static func root(of backend: BackendID) -> BackendLocation { BackendLocation(backend: backend, item: "") }
    public var isRoot: Bool { item.isEmpty }
}

public struct BackendRoot: Equatable, Sendable {
    public enum Kind: String, Sendable { case filesystem, catalog }

    public let location: BackendLocation
    public let kind: Kind
    public let displayName: String
    public let artworkName: String
    public let detail: String?

    public init(location: BackendLocation, kind: Kind, displayName: String, artworkName: String, detail: String? = nil) {
        self.location = location
        self.kind = kind
        self.displayName = displayName
        self.artworkName = artworkName
        self.detail = detail
    }
}

public extension BackendID {
    static let applications = BackendID("applications")
    static let musicLibrary = BackendID("music")
}

@MainActor
public protocol Backend: AnyObject {
    var id: BackendID { get }
    var root: BackendRoot { get }
    func sidebarUpdates() -> AsyncStream<BackendSidebar>
}
