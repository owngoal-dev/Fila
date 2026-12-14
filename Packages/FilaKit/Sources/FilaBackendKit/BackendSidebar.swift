import Foundation

public struct BackendSidebar: Sendable, Equatable {
    public let places: [SidebarRow]
    public let favorites: [SidebarRow]
    public let recents: [SidebarVisit]

    public init(places: [SidebarRow], favorites: [SidebarRow] = [], recents: [SidebarVisit] = []) {
        self.places = places
        self.favorites = favorites
        self.recents = recents
    }

    public static let empty = BackendSidebar(places: [])
}

public struct SidebarRow: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case root, bootstrap, home, bootstrapHome, pictures, inbox, trash
        case mount(readOnly: Bool)
        case favorite
        case named(String)
    }

    public let id: String
    public let location: BackendLocation
    public let path: ServicePath?
    public let kind: Kind

    public init(id: String, location: BackendLocation, path: ServicePath?, kind: Kind) {
        self.id = id
        self.location = location
        self.path = path
        self.kind = kind
    }
}

public struct SidebarVisit: Sendable, Hashable {
    public let location: BackendLocation
    public let path: ServicePath
    public let visited: Date?

    public init(location: BackendLocation, path: ServicePath, visited: Date?) {
        self.location = location
        self.path = path
        self.visited = visited
    }
}
