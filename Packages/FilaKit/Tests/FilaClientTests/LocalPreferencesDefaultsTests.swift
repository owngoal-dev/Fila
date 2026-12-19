import FilaBackendKit
@testable import FilaClient
import Foundation
import Testing

@Suite("Legacy local preference keys")
@MainActor
struct LocalPreferencesDefaultsTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "wiki.qaq.fila.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test
    func `Nothing stored loads as nothing chosen, not as empty`() throws {
        try withDefaults { defaults in
            let loaded = try LocalPreferencesDefaults(defaults: defaults).load()
            #expect(loaded?.files.favorites == nil && loaded?.files.recents.isEmpty == true && loaded?.files.lastDirectory == nil)
            #expect(loaded?.files.sortKey == .name && loaded?.presetOrder.isEmpty == true)
        }
    }

    @Test
    func `An existing installation's keys read back as they were written`() throws {
        try withDefaults { defaults in
            defaults.set(["/var/mobile/Documents", "/etc"], forKey: "favorites")
            defaults.set(["/var/mobile", "/var/mobile/file.txt", "/"], forKey: "recents")
            defaults.set(["/var/mobile/file.txt"], forKey: "recentFiles")
            defaults.set("/var/mobile", forKey: "lastDirectory")
            defaults.set("size", forKey: "sortKey"); defaults.set(false, forKey: "sortAscending")
            defaults.set(true, forKey: "showsHidden"); defaults.set("grid", forKey: "layout")
            defaults.set(["/etc": "list", "bad/../path": "grid"], forKey: "folderLayouts")
            defaults.set([7, 0, 99], forKey: "presetOrder"); defaults.set([4], forKey: "hiddenPresets")

            let loaded = try #require(try LocalPreferencesDefaults(defaults: defaults).load())
            #expect(loaded.files.favorites?.map(\.description) == ["var/mobile/Documents", "etc"])
            #expect(loaded.files.recents.map(\.path.description) == ["var/mobile", ""] && loaded.files.recents.allSatisfy { $0.visited == nil })
            #expect(loaded.files.lastDirectory?.description == "var/mobile")
            #expect(loaded.files.sortKey == .size && !loaded.files.sortAscending && loaded.files.showsHidden && loaded.files.layout == .grid)
            #expect(try loaded.files.folderLayouts == [ServicePath("etc"): .list])
            #expect(loaded.presetOrder == [.trash, .root] && loaded.hiddenPresets == [.pictures])
        }
    }

    @Test
    func `Legacy layout keys that name one folder load as one entry instead of trapping`() throws {
        try withDefaults { defaults in
            defaults.set(["/var/mobile/Documents": "grid", "/var/mobile/Documents/": "list", "var/mobile/Documents": "list"], forKey: "folderLayouts")
            let loaded = try #require(try LocalPreferencesDefaults(defaults: defaults).load())
            #expect(try loaded.files.folderLayouts == [ServicePath("var/mobile/Documents"): .grid])
        }
    }

    @Test
    func `Saving writes the legacy keys, dated visits beside the path list, and round-trips`() throws {
        try withDefaults { defaults in
            let storage = LocalPreferencesDefaults(defaults: defaults), when = Date(timeIntervalSince1970: 1_700_000_000)
            var value = try LocalFilePreferences(
                files: FileBackendPreferences(
                    favorites: [],
                    recents: [.init(path: ServicePath("var/mobile"), visited: when), .init(path: ServicePath("etc"), visited: nil)],
                    lastDirectory: ServicePath("var"), sortKey: .date, sortAscending: false, showsHidden: true,
                    layout: .grid, folderLayouts: [ServicePath("var"): .list],
                ),
                presetOrder: [.mobile, .root], hiddenPresets: [.trash, .inbox], favoritesInstallRoot: "/var/jb",
            )
            try storage.save(value)
            #expect(defaults.stringArray(forKey: "favorites") == [] && defaults.string(forKey: "favoritesInstallRoot") == "/var/jb")
            #expect(defaults.stringArray(forKey: "recents") == ["/var/mobile", "/etc"])
            #expect(defaults.dictionary(forKey: "recentVisits") as? [String: Double] == ["/var/mobile": when.timeIntervalSince1970])
            #expect(defaults.string(forKey: "lastDirectory") == "/var" && defaults.dictionary(forKey: "folderLayouts") as? [String: String] == ["/var": "list"])
            #expect(defaults.array(forKey: "presetOrder") as? [Int] == [3, 0] && defaults.array(forKey: "hiddenPresets") as? [Int] == [6, 7])
            #expect(try storage.load() == value)

            value.files.favorites = nil; value.favoritesInstallRoot = nil
            try storage.save(value)
            #expect(defaults.object(forKey: "favorites") == nil && defaults.object(forKey: "favoritesInstallRoot") == nil)
            #expect(try storage.load()?.files.favorites == nil)
        }
    }

    @Test
    func `A save touches only the keys whose value changed, so unknown values elsewhere survive`() throws {
        try withDefaults { defaults in
            defaults.set([4, 99], forKey: "hiddenPresets"); defaults.set(["/var//odd"], forKey: "favorites")
            let storage = LocalPreferencesDefaults(defaults: defaults)
            var value = try #require(try storage.load())
            value.files.lastDirectory = try ServicePath("var")
            try storage.save(value)
            #expect(defaults.array(forKey: "hiddenPresets") as? [Int] == [4, 99] && defaults.stringArray(forKey: "favorites") == ["/var//odd"] && defaults.string(forKey: "lastDirectory") == "/var")

            try LocalPreferencesDefaults(defaults: defaults).save(LocalFilePreferences(hiddenPresets: [.trash]))
            #expect(defaults.array(forKey: "hiddenPresets") as? [Int] == [7])
        }
    }

    @Test
    func `Favorite names and folders-first round-trip and clean up when cleared`() throws {
        try withDefaults { defaults in
            defaults.set(["/var/mobile/Documents": " Docs ", "/etc": "   ", "/var/mobile/Documents/": "Dup"], forKey: "favoriteNames")
            defaults.set(false, forKey: "foldersFirst")
            let storage = LocalPreferencesDefaults(defaults: defaults)
            var loaded = try #require(try storage.load())
            #expect(try loaded.files.favoriteNames == [ServicePath("var/mobile/Documents"): "Docs"])
            #expect(!loaded.files.foldersFirst)

            loaded.files.favoriteNames = [:]
            loaded.files.foldersFirst = true
            try storage.save(loaded)
            #expect(defaults.object(forKey: "favoriteNames") == nil)
            #expect(defaults.object(forKey: "foldersFirst") as? Bool == true)
            let reloaded = try #require(try storage.load())
            #expect(reloaded.files.favoriteNames.isEmpty && reloaded.files.foldersFirst)
        }
    }
}
