import FilaBackendKit
import FilaLog
import Foundation

@MainActor
public final class WebDAVBackend: FileBackend {
    public nonisolated static var bundle: Bundle { Bundle(for: WebDAVBackend.self) }

    public let id: BackendID
    public var root: BackendRoot {
        BackendRoot(location: .root(of: id), kind: .filesystem, displayName: profile.displayName, artworkName: "shared-folder", detail: profile.detail)
    }

    public private(set) var profile: WebDAVProfile
    public private(set) var preferences: FileBackendPreferences
    public private(set) var loadFailure: Error?

    private let storage: any DefaultStorage<FileBackendPreferences>
    private let credentials: any CredentialStore
    private let pollInterval: TimeInterval
    private var recordsVisits = true
    private var subscribers: [UUID: AsyncStream<BackendSidebar>.Continuation] = [:]
    private var service: WebDAVFileService?
    private var isRetired = false

    public init(
        profile: WebDAVProfile,
        storage: any DefaultStorage<FileBackendPreferences>,
        credentials: any CredentialStore,
        pollInterval: TimeInterval = RemoteDirectoryObservation.pollInterval,
    ) {
        self.profile = profile
        self.storage = storage
        self.credentials = credentials
        self.pollInterval = pollInterval
        id = profile.backendID
        do {
            preferences = try storage.load() ?? FileBackendPreferences()
        } catch {
            preferences = FileBackendPreferences()
            loadFailure = error
            FilaLog.error("webdav: preferences for \(profile.backendID) unreadable, running on defaults: \(error)")
        }
    }

    public func fileService() async throws -> any FileService {
        if isRetired { throw WebDAVError.removed }
        if let service { return service }
        let password = profile.username == nil ? nil : try credentials.secret(for: profile.credentialKey)
        guard let service = WebDAVFileService(profile: profile, password: password, pollInterval: pollInterval) else {
            throw WebDAVError.notWebDAV
        }
        self.service = service
        return service
    }

    public func disconnect() async {
        guard let service else { return }
        self.service = nil
        await service.disconnect()
    }

    public func retire() {
        isRetired = true
        Task { await disconnect() }
    }

    public func update(profile: WebDAVProfile) async {
        precondition(profile.id == self.profile.id, "a profile naming another server is another backend")
        self.profile = profile
        await disconnect()
        publish()
    }

    public func setObservationPaused(_ paused: Bool) { service?.observation.setPaused(paused) }
    public func invalidate(_ directories: [ServicePath]) { service?.invalidate(directories) }

    public func sidebarUpdates() -> AsyncStream<BackendSidebar> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            subscribers[token] = continuation
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.subscribers[token] = nil } }
            continuation.yield(sidebar())
        }
    }

    public func sidebar() -> BackendSidebar {
        BackendSidebar(
            places: [SidebarRow(id: "root", location: location(.root), path: .root, kind: .root)],
            favorites: (preferences.favorites ?? []).map { SidebarRow(id: $0.description, location: location($0), path: $0, kind: .favorite) },
            recents: preferences.recents.map { SidebarVisit(location: location($0.path), path: $0.path, visited: $0.visited) },
        )
    }

    public func isFavorite(_ path: ServicePath) -> Bool { preferences.favorites?.contains(path) ?? false }

    public func setFavorite(_ path: ServicePath, included: Bool) throws {
        try update { preferences in
            var list = preferences.favorites ?? []
            list.removeAll { $0 == path }
            if included { list.append(path) }
            preferences.favorites = list
        }
    }

    public func recordVisit(_ path: ServicePath) throws {
        guard recordsVisits else { return }
        try update { $0.noteVisit(path, at: Date()) }
    }

    public func forgetVisit(_ path: ServicePath) throws { try update { $0.recents.removeAll { $0.path == path } } }

    public func setRecordsVisits(_ enabled: Bool) throws {
        recordsVisits = enabled
        if !enabled { try update { $0.recents = [] } }
    }

    public func setLastDirectory(_ path: ServicePath?) throws { try update(publishes: false) { $0.lastDirectory = path } }

    private func location(_ path: ServicePath) -> BackendLocation { BackendLocation(backend: id, item: path.description) }

    private func update(publishes: Bool = true, _ change: (inout FileBackendPreferences) -> Void) throws {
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
