import Foundation

public enum FileSortKey: String, CaseIterable, Codable, Sendable {
    case name, date, size, kind
}

public enum BrowserLayout: String, CaseIterable, Codable, Sendable {
    case list, grid
}

public struct FileBackendPreferences: Codable, Equatable, Sendable {
    public struct Visit: Codable, Equatable, Sendable {
        public var path: ServicePath
        public var visited: Date?

        public init(path: ServicePath, visited: Date?) {
            self.path = path
            self.visited = visited
        }
    }

    public var favorites: [ServicePath]?
    public var favoriteNames: [ServicePath: String]
    public var recents: [Visit]
    public var lastDirectory: ServicePath?
    public var sortKey: FileSortKey
    public var sortAscending: Bool
    public var foldersFirst: Bool
    public var showsHidden: Bool
    public var layout: BrowserLayout
    public var folderLayouts: [ServicePath: BrowserLayout]

    public init(
        favorites: [ServicePath]? = nil,
        favoriteNames: [ServicePath: String] = [:],
        recents: [Visit] = [],
        lastDirectory: ServicePath? = nil,
        sortKey: FileSortKey = .name,
        sortAscending: Bool = true,
        foldersFirst: Bool = true,
        showsHidden: Bool = false,
        layout: BrowserLayout = .list,
        folderLayouts: [ServicePath: BrowserLayout] = [:],
    ) {
        self.favorites = favorites
        self.favoriteNames = favoriteNames
        self.recents = recents
        self.lastDirectory = lastDirectory
        self.sortKey = sortKey
        self.sortAscending = sortAscending
        self.foldersFirst = foldersFirst
        self.showsHidden = showsHidden
        self.layout = layout
        self.folderLayouts = folderLayouts
    }

    private enum CodingKeys: String, CodingKey {
        case favorites, favoriteNames, recents, lastDirectory, sortKey, sortAscending, foldersFirst, showsHidden, layout, folderLayouts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        favorites = try container.decodeIfPresent([ServicePath].self, forKey: .favorites)
        favoriteNames = try container.decodeIfPresent([ServicePath: String].self, forKey: .favoriteNames) ?? [:]
        recents = try container.decodeIfPresent([Visit].self, forKey: .recents) ?? []
        lastDirectory = try container.decodeIfPresent(ServicePath.self, forKey: .lastDirectory)
        sortKey = try container.decodeIfPresent(FileSortKey.self, forKey: .sortKey) ?? .name
        sortAscending = try container.decodeIfPresent(Bool.self, forKey: .sortAscending) ?? true
        foldersFirst = try container.decodeIfPresent(Bool.self, forKey: .foldersFirst) ?? true
        showsHidden = try container.decodeIfPresent(Bool.self, forKey: .showsHidden) ?? false
        layout = try container.decodeIfPresent(BrowserLayout.self, forKey: .layout) ?? .list
        folderLayouts = try container.decodeIfPresent([ServicePath: BrowserLayout].self, forKey: .folderLayouts) ?? [:]
    }

    public static let recentLimit = 40
    public static let folderLayoutLimit = 200

    public mutating func noteVisit(_ path: ServicePath, at date: Date) {
        recents.removeAll { $0.path == path }
        recents.insert(Visit(path: path, visited: date), at: 0)
        if recents.count > Self.recentLimit { recents.removeLast(recents.count - Self.recentLimit) }
    }

    public func layout(for path: ServicePath) -> BrowserLayout { folderLayouts[path] ?? layout }

    public mutating func setLayout(_ value: BrowserLayout, for path: ServicePath) {
        layout = value
        if folderLayouts.count >= Self.folderLayoutLimit, folderLayouts[path] == nil {
            folderLayouts = [:]
        }
        folderLayouts[path] = value
    }
}
