import FilaBackendKit
@testable import FilaClient
import FilaProtocol
import Foundation
import Testing

@Suite("Local backend preferences")
@MainActor
struct LocalFileBackendPreferencesTests {
    private struct Boom: Error {}

    private func full(_ storage: MemoryStorage<LocalFilePreferences>? = nil) -> LocalFileBackend {
        LocalFileBackend(access: LocalFileService(), storage: storage ?? MemoryStorage())
    }

    private func sandboxed(_ storage: MemoryStorage<LocalFilePreferences>? = nil) -> LocalFileBackend {
        SandboxedLocalFileBackend(documents: URL(fileURLWithPath: "/tmp/fila-sandbox", isDirectory: true), storage: storage ?? MemoryStorage())
    }

    @Test
    func `Absent favourites are the defaults; explicitly empty ones stay empty`() throws {
        let storage = MemoryStorage<LocalFilePreferences>(), backend = full(storage)
        #expect(backend.favorites == LocalFileBackend.fullRootFavorites && sandboxed().favorites.isEmpty)
        for path in LocalFileBackend.fullRootFavorites { try backend.setFavorite(path, included: false) }
        #expect(backend.favorites.isEmpty && storage.stored?.files.favorites == [] && full(storage).favorites.isEmpty)
    }

    @Test
    func `Favourites toggle, deduplicate and persist in the user's order`() throws {
        let storage = MemoryStorage<LocalFilePreferences>(), backend = sandboxed(storage)
        let a = try ServicePath("a"), b = try ServicePath("b")
        try backend.setFavorite(a, included: true); try backend.setFavorite(b, included: true); try backend.setFavorite(a, included: true)
        #expect(backend.favorites == [a, b] && backend.isFavorite(a) && storage.saveCount == 2)
        try backend.setFavorite(a, included: false)
        #expect(backend.favorites == [b] && !backend.isFavorite(a))
    }

    @Test
    func `Favourites inside a relocated bootstrap follow it to a new root`() throws {
        let old = "/private/var/containers/Bundle/Application/.jbroot-OLD"
        let new = "/private/var/containers/Bundle/Application/.jbroot-NEW"
        let storage = try MemoryStorage(LocalFilePreferences(
            files: FileBackendPreferences(favorites: [
                ServicePath(old + "/var/mobile/x"),
                ServicePath("var/containers/Bundle/Application/.jbroot-OLD/var/mobile/x"),
                ServicePath("var/mobile/Documents"),
                ServicePath("jbroot/etc/apt"),
                ServicePath(old + "-sibling/y"),
            ]),
            favoritesInstallRoot: old,
        ))
        let backend = full(storage)
        backend.handshakeLanded(LocalHello(protocolVersion: 1, backend: .daemon(installRoot: new)))
        let expected = try [
            ServicePath(new + "/var/mobile/x"),
            ServicePath("var/containers/Bundle/Application/.jbroot-NEW/var/mobile/x"),
            ServicePath("var/mobile/Documents"),
            ServicePath(new + "/etc/apt"),
            ServicePath(old + "-sibling/y"),
        ]
        #expect(backend.favorites == expected && storage.stored?.favoritesInstallRoot == new && storage.stored?.files.favorites == expected)
        #expect(try backend.isFavorite(ServicePath(new + "/var/mobile/x")))
    }

    @Test
    func `Nothing moves while the old bootstrap is still on disk`() throws {
        let scratch = LocalScratch(), old = scratch.directory("jb-A"), saved = try [ServicePath(old + "/x")]
        let storage = MemoryStorage(LocalFilePreferences(files: FileBackendPreferences(favorites: saved), favoritesInstallRoot: old))
        let backend = full(storage), new = scratch.root + "/jb-B"
        backend.handshakeLanded(LocalHello(protocolVersion: 1, backend: .daemon(installRoot: new)))
        #expect(backend.favorites == saved && storage.stored?.favoritesInstallRoot == new)
    }

    @Test
    func `The first relocated root is recorded without moving anything`() throws {
        let root = "/private/preboot/UUID/jb-A/procursus"
        let saved = try [ServicePath("private/preboot/UUID/jb-Z/procursus/x"), ServicePath("var/jb/y")]
        let storage = MemoryStorage(LocalFilePreferences(files: FileBackendPreferences(favorites: saved)))
        let backend = full(storage)
        backend.handshakeLanded(LocalHello(protocolVersion: 1, backend: .daemon(installRoot: root)))
        #expect(backend.favorites == saved && storage.stored?.favoritesInstallRoot == root)
    }

    @Test
    func `Rootful, in-process and sandboxed backends leave the favourites and the root alone`() throws {
        let saved = try [ServicePath("jbroot"), ServicePath("var/mobile/x")]
        for hello in [LocalBackend.daemon(installRoot: ""), .local(reach: .user)] {
            let storage = MemoryStorage(LocalFilePreferences(files: FileBackendPreferences(favorites: saved)))
            let backend = full(storage)
            backend.handshakeLanded(LocalHello(protocolVersion: 1, backend: hello))
            #expect(backend.favorites == saved && storage.saveCount == 0)
        }
        let storage = MemoryStorage(LocalFilePreferences(files: FileBackendPreferences(favorites: saved)))
        let backend = sandboxed(storage)
        backend.handshakeLanded(LocalHello(protocolVersion: 1, backend: .daemon(installRoot: "/var/jb")))
        #expect(backend.favorites == saved && storage.saveCount == 0)
    }

    @Test
    func `Visits are dated, newest first, deduplicated and capped; undated history survives`() throws {
        let legacy = try FileBackendPreferences.Visit(path: ServicePath("old"), visited: nil)
        let backend = full(MemoryStorage(LocalFilePreferences(files: FileBackendPreferences(recents: [legacy]))))
        #expect(backend.recents == [legacy])

        let before = Date()
        try backend.recordVisit(ServicePath("one")); try backend.recordVisit(ServicePath("two")); try backend.recordVisit(ServicePath("one"))
        #expect(backend.recents.map(\.path.description) == ["one", "two", "old"])
        #expect(try #require(backend.recents[0].visited) >= before && backend.recents[2].visited == nil)

        for index in 0 ..< FileBackendPreferences.recentLimit + 5 { try backend.recordVisit(ServicePath("dir-\(index)")) }
        #expect(backend.recents.count == FileBackendPreferences.recentLimit)
        #expect(backend.recents.first?.path.description == "dir-\(FileBackendPreferences.recentLimit + 4)")

        try backend.forgetVisit(ServicePath("dir-0"))
        #expect(!backend.recents.contains { $0.path.description == "dir-0" })
    }

    @Test
    func `Turning history off clears it and stops recording; on records again`() throws {
        let backend = full()
        try backend.recordVisit(ServicePath("one"))
        try backend.setRecordsVisits(false)
        #expect(backend.recents.isEmpty)
        try backend.recordVisit(ServicePath("two"))
        #expect(backend.recents.isEmpty)
        try backend.setRecordsVisits(true)
        try backend.recordVisit(ServicePath("two"))
        #expect(backend.recents.map(\.path.description) == ["two"])
    }

    @Test
    func `Listing options and per-folder layouts persist; the layout map drops wholesale at its cap`() throws {
        let storage = MemoryStorage<LocalFilePreferences>(), backend = full(storage)
        #expect(backend.sortKey == .name && backend.sortAscending && !backend.showsHidden)
        try backend.setSort(key: .size, ascending: false)
        try backend.setShowsHidden(true)
        try backend.setLastDirectory(ServicePath("var/mobile"))
        let folder = try ServicePath("var")
        #expect(backend.layout(for: folder) == .list)
        try backend.setLayout(.grid, for: folder)
        #expect(backend.layout(for: folder) == .grid && backend.layout(for: .root) == .grid)

        let again = full(storage)
        #expect(again.sortKey == .size && !again.sortAscending && again.showsHidden)
        #expect(try again.lastDirectory == ServicePath("var/mobile") && again.layout(for: folder) == .grid)

        for index in 1 ..< FileBackendPreferences.folderLayoutLimit { try again.setLayout(.list, for: ServicePath("f\(index)")) }
        #expect(again.preferences.files.folderLayouts.count == FileBackendPreferences.folderLayoutLimit)
        try again.setLayout(.grid, for: ServicePath("f1"))
        #expect(again.preferences.files.folderLayouts.count == FileBackendPreferences.folderLayoutLimit)
        try again.setLayout(.grid, for: ServicePath("overflow"))
        #expect(again.preferences.files.folderLayouts.count == 1)
    }

    @Test
    func `Presets keep their order, append unplaced ones, and hide without forgetting`() throws {
        let backend = full()
        #expect(backend.orderedPresets == LocalPreset.allCases)
        try backend.setPresetOrder([.trash, .root])
        #expect(backend.orderedPresets.prefix(2) == [.trash, .root] && Set(backend.orderedPresets) == Set(LocalPreset.allCases))
        try backend.setPreset(.pictures, enabled: false)
        #expect(!backend.isPresetEnabled(.pictures) && backend.orderedPresets.contains(.pictures))
        try backend.setPreset(.pictures, enabled: true)
        #expect(backend.isPresetEnabled(.pictures))
    }

    @Test
    func `A store that failed to load is never written over`() throws {
        let storage = try MemoryStorage(LocalFilePreferences(files: FileBackendPreferences(favorites: [ServicePath("keep")])))
        storage.failure = Boom()
        let backend = full(storage)
        #expect(backend.loadFailure != nil && backend.favorites == LocalFileBackend.fullRootFavorites)
        storage.failure = nil
        #expect(throws: Boom.self) { try backend.setFavorite(ServicePath("new"), included: true) }
        #expect(try storage.stored?.files.favorites == [ServicePath("keep")] && storage.saveCount == 0)
    }

    @Test
    func `A failed save keeps the prior state visible and reports the error`() throws {
        let storage = MemoryStorage<LocalFilePreferences>(), backend = full(storage)
        storage.failure = Boom()
        #expect(throws: Boom.self) { try backend.setFavorite(ServicePath("new"), included: true) }
        #expect(backend.favorites == LocalFileBackend.fullRootFavorites)
    }

    private final class Snapshots: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [BackendSidebar] = []
        private var task: Task<Void, Never>?
        var all: [BackendSidebar] { lock.withLock { received } }
        var latest: BackendSidebar? { all.last }

        init(_ stream: AsyncStream<BackendSidebar>) {
            task = Task { [weak self] in
                for await snapshot in stream {
                    guard let self else { return }
                    lock.withLock { self.received.append(snapshot) }
                }
            }
        }

        func latest(where condition: @escaping (BackendSidebar) -> Bool, within seconds: Double = 10) async -> BackendSidebar? {
            _ = await eventually(within: seconds) { self.latest.map(condition) == true }
            return latest.flatMap { condition($0) ? $0 : nil }
        }

        deinit { task?.cancel() }
    }

    @Test
    func `Sidebar streams start with the current snapshot, replace it on change, and each subscriber sees the latest`() async throws {
        let backend = sandboxed(), first = Snapshots(backend.sidebarUpdates())
        var second = backend.sidebarUpdates().makeAsyncIterator()
        let initial = await first.latest(where: { _ in true })
        #expect(initial?.favorites.isEmpty == true && initial?.places.isEmpty == true)

        try backend.setFavorite(ServicePath("a"), included: true); try backend.setFavorite(ServicePath("b"), included: true)
        let latest = await first.latest(where: { $0.favorites.count == 2 })
        #expect(latest?.favorites.map(\.path?.description) == ["a", "b"] && latest?.favorites.first?.kind == .favorite)
        #expect(latest?.favorites.first?.location == BackendLocation(backend: backend.id, item: "a"))
        #expect(await second.next()?.favorites.count == 2)

        try backend.recordVisit(ServicePath("a"))
        #expect(await first.latest(where: { !$0.recents.isEmpty })?.recents.map(\.path.description) == ["a"])

        let count = first.all.count
        try backend.setShowsHidden(true)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(first.all.count == count)

        backend.handshakeLanded(LocalHello(protocolVersion: 1, backend: .local(reach: .container)))
        let placed = await first.latest(where: { !$0.places.isEmpty })
        #expect(placed?.places.map(\.kind) == [.home] && placed?.places.first?.id == LocalFileBackend.placeID(.root))
    }

    @Test
    func `Places follow the handshake: bootstrap only under a relocated daemon, trash always, presets ordered and hidden`() throws {
        let scratch = LocalScratch()
        scratch.directory("var/mobile/Media/DCIM"); scratch.directory("jb")
        let inbox = scratch.directory("inbox")
        let backend = LocalFileBackend(
            access: LocalFileService(), rootPath: scratch.root, displayName: "Scratch", artworkName: "folder",
            storage: MemoryStorage(), environment: .init(inboxDirectory: inbox, trashVolume: scratch.root), defaultFavorites: [],
        )
        var rows = backend.availablePlaces(backend: .daemon(installRoot: ""))
        #expect(rows[.root]?.kind == .root && rows[.bootstrap] == nil && rows[.inbox]?.path?.description == "inbox" && rows[.mobile] == nil && rows[.trash]?.kind == .trash)
        #expect(backend.trashDirectory(backend: .daemon(installRoot: "")).hasPrefix(scratch.root))
        #expect(backend.trashDirectory(backend: .local(reach: .user)) == "/private/var/mobile/.fila-trash")

        let jb = scratch.path("jb")
        rows = backend.availablePlaces(backend: .daemon(installRoot: jb))
        #expect(rows[.bootstrap]?.path?.description == "jb" && backend.trashDirectory(backend: .daemon(installRoot: jb)).hasPrefix(jb))
        #expect(backend.bootstrapHome(backend: .daemon(installRoot: jb)) == nil)
        scratch.directory("jb/var/mobile")
        let bootstrapHome = backend.bootstrapHome(backend: .daemon(installRoot: jb))
        #expect(bootstrapHome?.path?.description == "jb/var/mobile" && bootstrapHome?.kind == .bootstrapHome && bootstrapHome?.id == LocalFileBackend.bootstrapHomeID)
        #expect(backend.bootstrapHome(backend: .daemon(installRoot: "")) == nil && backend.bootstrapHome(backend: .local(reach: .user)) == nil)

        rows = backend.availablePlaces(backend: .local(reach: .container))
        #expect(Set(rows.keys) == [.root, .inbox] && rows[.root]?.kind == .home)

        backend.handshakeLanded(LocalHello(protocolVersion: 1, backend: .daemon(installRoot: "")))
        try backend.setPresetOrder([.trash, .inbox, .root])
        try backend.setPreset(.inbox, enabled: false)
        #expect(backend.sidebar().places.map(\.id) == [LocalFileBackend.placeID(.trash), LocalFileBackend.placeID(.root)])
    }

    @Test
    func `A sandboxed app keeps its trash in Documents, where it may write, and offers it as a place`() throws {
        let backend = SandboxedLocalFileBackend(
            access: LocalFileService(), storage: MemoryStorage(), environment: .init(inboxDirectory: nil, trashVolume: "/private/var"),
        )
        let row = try #require(backend.availablePlaces(backend: .local(reach: .container))[.trash])
        #expect(row.kind == .trash && row.path?.description == FilaTrash.directoryName)
        #expect(try backend.trashDirectory(backend: .local(reach: .container)) == backend.absolutePath(ServicePath(FilaTrash.directoryName)))
    }

    @Test
    func `Favorite custom names persist, clear when blank or removed, and follow an install root relocation`() throws {
        let storage = MemoryStorage<LocalFilePreferences>(), backend = full(storage)
        let docs = try ServicePath("var/mobile/Documents")
        let custom = try ServicePath("var/containers/jb-old/usr/bin")
        try backend.setFavorite(custom, included: true)
        try backend.setFavoriteName("  My Docs  ", for: docs)
        try backend.setFavoriteName("Tools", for: custom)
        #expect(backend.favoriteName(for: docs) == "My Docs")
        #expect(backend.favoriteName(for: custom) == "Tools")

        // Blank name clears custom title without removing favorite.
        try backend.setFavoriteName("   ", for: docs)
        #expect(backend.favoriteName(for: docs) == nil && backend.isFavorite(docs))

        // Removing favorite also removes its custom name.
        try backend.setFavoriteName("Temporary", for: docs)
        try backend.setFavorite(docs, included: false)
        #expect(backend.favoriteName(for: docs) == nil)

        // Setting a name on a non-favorite path is a no-op.
        try backend.setFavoriteName("Ignored", for: docs)
        #expect(backend.favoriteName(for: docs) == nil)

        // Relocating install root migrates favoriteNames keys alongside favorites.
        let old = "/private/var/containers/jb-old", new = "/private/var/containers/jb-new"
        let relocatedStorage = try MemoryStorage(LocalFilePreferences(
            files: FileBackendPreferences(
                favorites: [ServicePath("var/containers/jb-old/usr/bin")],
                favoriteNames: [ServicePath("var/containers/jb-old/usr/bin"): "Tools"],
            ),
            favoritesInstallRoot: old,
        ))
        let relocated = full(relocatedStorage)
        relocated.handshakeLanded(LocalHello(protocolVersion: 1, backend: .daemon(installRoot: new)))
        let moved = try ServicePath("var/containers/jb-new/usr/bin")
        #expect(relocated.favorites == [moved])
        #expect(relocated.favoriteName(for: moved) == "Tools")
    }

    @Test
    func `Folders-first preference defaults to true, persists, and decodes legacy JSON safely`() throws {
        let storage = MemoryStorage<LocalFilePreferences>(), backend = full(storage)
        #expect(backend.foldersFirst)
        try backend.setFoldersFirst(false)
        #expect(!backend.foldersFirst)
        #expect(!full(storage).foldersFirst)

        let legacyJSON = Data("""
        {"recents":[],"sortKey":"name","sortAscending":true,"showsHidden":false,"layout":"list","folderLayouts":[]}
        """.utf8)
        let decoded = try JSONDecoder().decode(FileBackendPreferences.self, from: legacyJSON)
        #expect(decoded.foldersFirst && decoded.favoriteNames.isEmpty)
    }
}
