import FilaBackendKit
import FilaFileOps
import FilaLog
import FilaProtocol
import Foundation

@MainActor
public class LocalFileBackend: FileBackend {
    public static let identifier = BackendID("local")

    public struct Environment: Sendable {
        public var inboxDirectory: String?
        public var trashVolume: String

        public init(inboxDirectory: String? = nil, trashVolume: String = "/private/var") {
            self.inboxDirectory = inboxDirectory
            self.trashVolume = trashVolume
        }
    }

    public let id: BackendID
    public let root: BackendRoot
    public let rootPath: String
    public let access: any LocalFileAccess
    public let environment: Environment
    public private(set) var preferences: LocalFilePreferences
    public private(set) var loadFailure: Error?
    public private(set) var hello: LocalHello?

    private let storage: any DefaultStorage<LocalFilePreferences>
    private let defaultFavorites: [ServicePath]
    private var recordsVisits = true
    private var subscribers: [UUID: AsyncStream<BackendSidebar>.Continuation] = [:]
    private let observation = DirectoryObservation()
    private lazy var service = LocalFileServiceAdapter(access: access, rootPath: rootPath, observation: observation)

    public init(
        access: any LocalFileAccess,
        rootPath: String,
        displayName: String,
        artworkName: String,
        storage: any DefaultStorage<LocalFilePreferences>,
        environment: Environment,
        defaultFavorites: [ServicePath],
    ) {
        precondition(rootPath.hasPrefix("/"), "a local root is an absolute path")
        id = LocalFileBackend.identifier
        self.access = access
        var normalized = rootPath
        while normalized.count > 1, normalized.hasSuffix("/") { normalized.removeLast() }
        self.rootPath = normalized
        self.storage = storage
        self.environment = environment
        self.defaultFavorites = defaultFavorites
        root = BackendRoot(
            location: .root(of: LocalFileBackend.identifier),
            kind: .filesystem,
            displayName: displayName,
            artworkName: artworkName,
        )
        do {
            preferences = try storage.load() ?? LocalFilePreferences()
        } catch {
            preferences = LocalFilePreferences()
            loadFailure = error
            FilaLog.error("local preferences unreadable, running on defaults: \(error)")
        }
    }

    public convenience init(
        access: any LocalFileAccess,
        storage: any DefaultStorage<LocalFilePreferences>,
        environment: Environment = Environment(),
    ) {
        self.init(
            access: access,
            rootPath: "/",
            displayName: "Local Files",
            artworkName: "drive-internal",
            storage: storage,
            environment: environment,
            defaultFavorites: LocalFileBackend.fullRootFavorites,
        )
    }

    static let fullRootFavorites: [ServicePath] = [
        "var/mobile/Documents", "var/mobile/Library/Preferences", "etc",
    ].compactMap { try? ServicePath($0) }

    public func fileService() async throws -> any FileService { service }
    public func absolutePath(_ path: ServicePath) -> String { service.absolutePath(path) }
    public func servicePath(forAbsolute absolute: String) -> ServicePath? { service.servicePath(forAbsolute: absolute) }

    /// Every spelling of `rootPath` the system may hand back (e.g. `/var/...` and `/private/var/...`).
    public var rootAliases: [String] {
        Self.pathAliases(for: rootPath)
    }

    nonisolated static func pathAliases(for path: String) -> [String] {
        var candidates = [path]
        let urlResolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if !candidates.contains(urlResolved) { candidates.append(urlResolved) }
        if let posixResolved = try? FilaPath.resolve(path), !candidates.contains(posixResolved) {
            candidates.append(posixResolved)
        }
        return candidates
    }

    public func service(rootedAt directory: String) -> any FileService {
        LocalFileServiceAdapter(access: access, rootPath: directory, observation: observation)
    }

    public func handshakeLanded(_ hello: LocalHello) {
        guard self.hello?.backend != hello.backend else { return }
        self.hello = hello
        if case let .daemon(installRoot) = hello.backend, !installRoot.isEmpty {
            followInstallRoot(installRoot)
        }
        publish()
    }

    public func invalidate(_ absolutePaths: [String]) { observation.invalidate(absolutePaths) }
    public func invalidate(_ directories: [ServicePath]) { observation.invalidate(directories.map(absolutePath)) }
    public func setObservationPaused(_ paused: Bool) { observation.setPaused(paused) }

    // MARK: - Favourites and history

    public var favorites: [ServicePath] { preferences.files.favorites ?? defaultFavorites }
    public func isFavorite(_ path: ServicePath) -> Bool { favorites.contains(path) }

    public func favoriteName(for path: ServicePath) -> String? {
        preferences.files.favoriteNames[path]
    }

    public func setFavoriteName(_ name: String?, for path: ServicePath) throws {
        guard isFavorite(path) else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        try update { next in
            if let trimmed, !trimmed.isEmpty {
                next.files.favoriteNames[path] = trimmed
            } else {
                next.files.favoriteNames.removeValue(forKey: path)
            }
        }
    }

    public func setFavorite(_ path: ServicePath, included: Bool) throws {
        var list = favorites
        if included {
            guard !list.contains(path) else { return }
            list.append(path)
        } else {
            guard list.contains(path) else { return }
            list.removeAll { $0 == path }
        }
        try update {
            $0.files.favorites = list
            if !included { $0.files.favoriteNames.removeValue(forKey: path) }
        }
    }

    private func followInstallRoot(_ installRoot: String) {
        guard rootPath == "/", loadFailure == nil,
              preferences.favoritesInstallRoot != installRoot,
              let newRoot = try? ServicePath(installRoot), !newRoot.isRoot else { return }
        let oldRoot = preferences.favoritesInstallRoot.flatMap { Self.isGone($0) ? try? ServicePath($0) : nil }
        do {
            try update(publishes: false) { next in
                next.favoritesInstallRoot = installRoot
                guard let saved = next.files.favorites else { return }
                var seen = Set<ServicePath>()
                next.files.favorites = saved
                    .map { Self.favorite($0, movedFrom: oldRoot, to: newRoot) }
                    .filter { seen.insert($0).inserted }
                if !next.files.favoriteNames.isEmpty {
                    var renamed: [ServicePath: String] = [:]
                    for (path, name) in next.files.favoriteNames.sorted(by: { $0.key.description < $1.key.description }) {
                        let moved = Self.favorite(path, movedFrom: oldRoot, to: newRoot)
                        if renamed[moved] == nil { renamed[moved] = name }
                    }
                    next.files.favoriteNames = renamed
                }
            }
        } catch {
            FilaLog.error("favourites not moved to the new install root: \(error)")
        }
    }

    static func favorite(_ path: ServicePath, movedFrom oldRoot: ServicePath?, to newRoot: ServicePath) -> ServicePath {
        if path.components.first == "jbroot" {
            let suffix = path.components.dropFirst()
            return (try? ServicePath(components: Array(suffix))).map(newRoot.appending) ?? path
        }
        guard let oldRoot, let first = path.components.first else { return path }
        // Resolve only the top-level alias (e.g. `/var` -> `/private/var`); the old root itself is already gone.
        let alias = (try? FilaPath.resolve("/" + first)).flatMap { try? ServicePath($0) }?.components ?? [first]
        let canonical = alias + path.components.dropFirst()
        guard canonical.starts(with: oldRoot.components) else { return path }
        var moved = newRoot.components + canonical.dropFirst(oldRoot.components.count)
        if alias != [first], moved.starts(with: alias) {
            moved = [first] + moved.dropFirst(alias.count)
        }
        return (try? ServicePath(components: moved)) ?? path
    }

    private static func isGone(_ absolute: String) -> Bool {
        guard !absolute.utf8.contains(0) else { return false }
        var info = stat()
        return lstat(absolute, &info) != 0 && errno == ENOENT
    }

    public var recents: [FileBackendPreferences.Visit] { preferences.files.recents }

    public func recordVisit(_ path: ServicePath) throws {
        guard recordsVisits else { return }
        try update { $0.files.noteVisit(path, at: Date()) }
    }

    public func forgetVisit(_ path: ServicePath) throws {
        guard recents.contains(where: { $0.path == path }) else { return }
        try update { $0.files.recents.removeAll { $0.path == path } }
    }

    public func setRecordsVisits(_ enabled: Bool) throws {
        recordsVisits = enabled
        if !enabled, !recents.isEmpty {
            try update { $0.files.recents = [] }
        }
    }

    // MARK: - Listing options

    public var lastDirectory: ServicePath? { preferences.files.lastDirectory }

    public func setLastDirectory(_ path: ServicePath) throws {
        guard lastDirectory != path else { return }
        try update(publishes: false) { $0.files.lastDirectory = path }
    }

    public var sortKey: FileSortKey { preferences.files.sortKey }
    public var sortAscending: Bool { preferences.files.sortAscending }
    public var foldersFirst: Bool { preferences.files.foldersFirst }
    public var showsHidden: Bool { preferences.files.showsHidden }

    public func setSort(key: FileSortKey, ascending: Bool) throws {
        try update(publishes: false) {
            $0.files.sortKey = key
            $0.files.sortAscending = ascending
        }
    }

    public func setFoldersFirst(_ foldersFirst: Bool) throws {
        try update(publishes: false) { $0.files.foldersFirst = foldersFirst }
    }

    public func setShowsHidden(_ shows: Bool) throws {
        try update(publishes: false) { $0.files.showsHidden = shows }
    }

    public func layout(for path: ServicePath) -> BrowserLayout { preferences.files.layout(for: path) }

    public func setLayout(_ layout: BrowserLayout, for path: ServicePath) throws {
        try update(publishes: false) { $0.files.setLayout(layout, for: path) }
    }

    // MARK: - Presets

    public var orderedPresets: [LocalPreset] { preferences.orderedPresets }
    public func isPresetEnabled(_ preset: LocalPreset) -> Bool { !preferences.hiddenPresets.contains(preset) }
    public func setPresetOrder(_ order: [LocalPreset]) throws { try update { $0.presetOrder = order } }

    public func setPreset(_ preset: LocalPreset, enabled: Bool) throws {
        try update {
            if enabled { $0.hiddenPresets.remove(preset) } else { $0.hiddenPresets.insert(preset) }
        }
    }

    // MARK: - Sidebar

    public func sidebarUpdates() -> AsyncStream<BackendSidebar> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            subscribers[token] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.subscribers[token] = nil }
            }
            continuation.yield(sidebar())
        }
    }

    public func sidebar() -> BackendSidebar {
        BackendSidebar(
            places: places(),
            favorites: favorites.map { SidebarRow(id: "favorite:\($0)", location: location($0), path: $0, kind: .favorite) },
            recents: recents.map { SidebarVisit(location: location($0.path), path: $0.path, visited: $0.visited) },
        )
    }

    func places() -> [SidebarRow] {
        guard let backend = hello?.backend else { return [] }
        let available = availablePlaces(backend: backend)
        return orderedPresets.filter(isPresetEnabled).flatMap { preset in
            [available[preset], preset == .mobile ? bootstrapHome(backend: backend) : nil].compactMap(\.self)
        }
    }

    func bootstrapHome(backend: LocalBackend) -> SidebarRow? {
        guard case let .daemon(installRoot) = backend, !installRoot.isEmpty else { return nil }
        let absolute = installRoot + "/var/mobile"
        guard let path = servicePath(forAbsolute: absolute), FileManager.default.fileExists(atPath: absolute) else { return nil }
        return SidebarRow(id: LocalFileBackend.bootstrapHomeID, location: location(path), path: path, kind: .bootstrapHome)
    }

    public func offersPreset(_ preset: LocalPreset) -> Bool {
        hello.map { availablePlaces(backend: $0.backend)[preset] != nil } ?? true
    }

    func availablePlaces(backend: LocalBackend) -> [LocalPreset: SidebarRow] {
        var rows: [LocalPreset: SidebarRow] = [:]
        func offer(_ preset: LocalPreset, _ absolute: String, _ kind: SidebarRow.Kind, checked: Bool = true) {
            guard let path = servicePath(forAbsolute: absolute) else { return }
            guard !checked || FileManager.default.fileExists(atPath: absolute) else { return }
            rows[preset] = SidebarRow(id: LocalFileBackend.placeID(preset), location: location(path), path: path, kind: kind)
        }
        if let inbox = environment.inboxDirectory { offer(.inbox, inbox, .inbox) }
        if case .local(.container) = backend {
            offer(.root, rootPath, .home, checked: false)
            return rows
        }
        offer(.root, rootPath, .root, checked: false)
        if case let .daemon(installRoot) = backend, !installRoot.isEmpty { offer(.bootstrap, installRoot, .bootstrap) }
        offer(.mobile, "/var/mobile", .home)
        offer(.pictures, "/var/mobile/Media/DCIM", .pictures)
        offer(.trash, trashDirectory(backend: backend), .trash, checked: false)
        return rows
    }

    public static func placeID(_ preset: LocalPreset) -> String { "\(preset)" }
    public static let bootstrapHomeID = placeID(.mobile) + ".bootstrap"

    public func trashDirectory(backend: LocalBackend) -> String {
        LocalFileBackend.trashDirectory(backend: backend, volume: environment.trashVolume)
    }

    public static func trashDirectory(backend: LocalBackend, volume: String) -> String {
        if case let .daemon(installRoot) = backend, !installRoot.isEmpty {
            return FilaTrash.directory(under: installRoot)
        }
        return FilaTrash.directory(under: volume)
    }

    private func location(_ path: ServicePath) -> BackendLocation {
        BackendLocation(backend: id, item: path.description)
    }

    private func update(publishes: Bool = true, _ change: (inout LocalFilePreferences) -> Void) throws {
        if let loadFailure { throw loadFailure }
        var next = preferences
        change(&next)
        guard next != preferences else { return }
        try storage.save(next)
        preferences = next
        if publishes { publish() }
    }

    private func publish() {
        let snapshot = sidebar()
        for continuation in subscribers.values { continuation.yield(snapshot) }
    }
}

@MainActor
public final class SandboxedLocalFileBackend: LocalFileBackend {
    public init(
        access: LocalFileService = LocalFileService(),
        documents: URL? = nil,
        storage: any DefaultStorage<LocalFilePreferences>,
        environment: Environment = Environment(),
    ) {
        super.init(
            access: access,
            rootPath: (documents ?? SandboxedLocalFileBackend.documentsDirectory()).path,
            displayName: "Documents",
            artworkName: "folder",
            storage: storage,
            environment: environment,
            defaultFavorites: [],
        )
    }

    static func documentsDirectory() -> URL {
        let paths = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true)
        return URL(fileURLWithPath: paths.first ?? NSHomeDirectory() + "/Documents", isDirectory: true)
    }
}
