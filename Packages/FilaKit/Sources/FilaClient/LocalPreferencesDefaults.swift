import FilaBackendKit
import Foundation

@MainActor
public final class LocalPreferencesDefaults: DefaultStorage {
    public typealias Value = LocalFilePreferences

    private let defaults: UserDefaults
    private var known: LocalFilePreferences?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() throws -> LocalFilePreferences? {
        let value = read()
        known = value
        return value
    }

    private func read() -> LocalFilePreferences {
        var files = FileBackendPreferences()
        if let favorites = defaults.stringArray(forKey: "favorites") {
            files.favorites = favorites.compactMap(Self.path)
        }
        let storedFavoriteNames = defaults.dictionary(forKey: "favoriteNames") as? [String: String] ?? [:]
        files.favoriteNames = Dictionary(
            storedFavoriteNames.sorted { $0.key < $1.key }.compactMap { absolute, raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, let path = Self.path(absolute) else { return nil }
                return (path, trimmed)
            },
            uniquingKeysWith: { first, _ in first },
        )
        let filesOnly = Set(defaults.stringArray(forKey: "recentFiles") ?? [])
        let visits = defaults.dictionary(forKey: "recentVisits") as? [String: Double] ?? [:]
        files.recents = (defaults.stringArray(forKey: "recents") ?? [])
            .filter { !filesOnly.contains($0) }
            .compactMap { absolute in
                Self.path(absolute).map {
                    FileBackendPreferences.Visit(path: $0, visited: visits[absolute].map(Date.init(timeIntervalSince1970:)))
                }
            }
        files.lastDirectory = defaults.string(forKey: "lastDirectory").flatMap(Self.path)
        files.sortKey = defaults.string(forKey: "sortKey").flatMap(FileSortKey.init) ?? .name
        files.sortAscending = defaults.object(forKey: "sortAscending") as? Bool ?? true
        files.foldersFirst = defaults.object(forKey: "foldersFirst") as? Bool ?? true
        files.showsHidden = defaults.object(forKey: "showsHidden") as? Bool ?? false
        files.layout = defaults.string(forKey: "layout").flatMap(BrowserLayout.init) ?? .list
        let layouts = defaults.dictionary(forKey: "folderLayouts") as? [String: String] ?? [:]
        // Sorted keys make duplicate spellings (`/a/b` vs `/a/b/`) resolve deterministically.
        files.folderLayouts = Dictionary(
            layouts.sorted { $0.key < $1.key }.compactMap { absolute, raw in
                guard let path = Self.path(absolute), let layout = BrowserLayout(rawValue: raw) else { return nil }
                return (path, layout)
            },
            uniquingKeysWith: { first, _ in first },
        )
        let order = (defaults.array(forKey: "presetOrder") as? [Int] ?? []).compactMap(LocalPreset.init(rawValue:))
        let hidden = Set((defaults.array(forKey: "hiddenPresets") as? [Int] ?? []).compactMap(LocalPreset.init(rawValue:)))
        return LocalFilePreferences(
            files: files,
            presetOrder: order,
            hiddenPresets: hidden,
            favoritesInstallRoot: defaults.string(forKey: "favoritesInstallRoot"),
        )
    }

    public func save(_ value: LocalFilePreferences) throws {
        let files = value.files
        let was = known
        func changed(_ keyPath: KeyPath<LocalFilePreferences, some Equatable>) -> Bool {
            was.map { $0[keyPath: keyPath] != value[keyPath: keyPath] } ?? true
        }
        func writeOptional<T>(_ key: String, _ item: T?) {
            if let item { defaults.set(item, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        if changed(\.files.favorites) { writeOptional("favorites", files.favorites?.map(Self.absolute)) }
        if changed(\.files.favoriteNames) {
            if files.favoriteNames.isEmpty {
                defaults.removeObject(forKey: "favoriteNames")
            } else {
                defaults.set(
                    Dictionary(uniqueKeysWithValues: files.favoriteNames.map { (Self.absolute($0.key), $0.value) }),
                    forKey: "favoriteNames",
                )
            }
        }
        if changed(\.files.recents) {
            defaults.set(files.recents.map { Self.absolute($0.path) }, forKey: "recents")
            var visits: [String: Double] = [:]
            for visit in files.recents {
                if let date = visit.visited { visits[Self.absolute(visit.path)] = date.timeIntervalSince1970 }
            }
            defaults.set(visits, forKey: "recentVisits")
            defaults.removeObject(forKey: "recentFiles")
        }
        if changed(\.files.lastDirectory) { writeOptional("lastDirectory", files.lastDirectory.map(Self.absolute)) }
        if changed(\.files.sortKey) { defaults.set(files.sortKey.rawValue, forKey: "sortKey") }
        if changed(\.files.sortAscending) { defaults.set(files.sortAscending, forKey: "sortAscending") }
        if changed(\.files.foldersFirst) { defaults.set(files.foldersFirst, forKey: "foldersFirst") }
        if changed(\.files.showsHidden) { defaults.set(files.showsHidden, forKey: "showsHidden") }
        if changed(\.files.layout) { defaults.set(files.layout.rawValue, forKey: "layout") }
        if changed(\.files.folderLayouts) {
            defaults.set(
                Dictionary(uniqueKeysWithValues: files.folderLayouts.map { (Self.absolute($0.key), $0.value.rawValue) }),
                forKey: "folderLayouts",
            )
        }
        if changed(\.presetOrder) { defaults.set(value.presetOrder.map(\.rawValue), forKey: "presetOrder") }
        if changed(\.hiddenPresets) { defaults.set(value.hiddenPresets.map(\.rawValue).sorted(), forKey: "hiddenPresets") }
        if changed(\.favoritesInstallRoot) { writeOptional("favoritesInstallRoot", value.favoritesInstallRoot) }
        known = value
    }

    static func path(_ absolute: String) -> ServicePath? { try? ServicePath(absolute) }
    static func absolute(_ path: ServicePath) -> String { "/" + path.description }
}
