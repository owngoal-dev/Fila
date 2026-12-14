import FilaBackendKit
import FilaClient
import FilaLog
import Foundation

@MainActor
public final class ApplicationBackend: Backend, ApplicationCapability {
    public let id = BackendID.applications
    public let root: BackendRoot
    public let local: LocalFileBackend

    public private(set) var preferences: ApplicationPreferences
    private let storage: any DefaultStorage<ApplicationPreferences>
    private var subscribers: [UUID: AsyncStream<BackendSidebar>.Continuation] = [:]
    private var changeSubscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var localUpdates: Task<Void, Never>?
    private(set) var catalog: Task<[InstalledApp], Never>?
    private var catalogBackend: LocalBackend?

    nonisolated static var bundle: Bundle { Bundle(for: ApplicationBackend.self) }

    public init(local: LocalFileBackend, storage: any DefaultStorage<ApplicationPreferences>) {
        self.local = local
        self.storage = storage
        root = BackendRoot(
            location: .root(of: .applications),
            kind: .catalog,
            displayName: String(localized: "Applications", bundle: ApplicationBackend.bundle),
            artworkName: "application",
        )
        do {
            preferences = try storage.load() ?? ApplicationPreferences()
        } catch {
            preferences = ApplicationPreferences()
            FilaLog.error("application preferences unreadable, running on defaults: \(error)")
        }
        localUpdates = Task { [weak self] in
            for await _ in local.sidebarUpdates() {
                guard let self, !Task.isCancelled else { return }
                let backend = local.hello?.backend
                if backend != catalogBackend {
                    catalogBackend = backend
                    catalog = nil
                }
                publish()
            }
        }
    }

    deinit { localUpdates?.cancel() }

    public var isEnabled: Bool {
        guard let backend = local.hello?.backend else { return false }
        if case .local(.container) = backend { return false }
        return true
    }

    public var sort: AppSort {
        get { preferences.sort }
        set { update { $0.sort = newValue } }
    }

    public var scope: AppScope {
        get { preferences.scope }
        set { update { $0.scope = newValue } }
    }

    public func applications(refresh: Bool = false) async -> [InstalledApp] {
        guard isEnabled, let files = try? await local.fileService() else { return [] }
        if refresh { catalog = nil }
        let read = catalog ?? Task { await ApplicationCatalog.load(files: files) }
        catalog = read
        let apps = await read.value
        guard catalog != read, !Task.isCancelled else { return apps }
        let again = catalog ?? Task { await ApplicationCatalog.load(files: files) }
        catalog = again
        return await again.value
    }

    public func locate(bundleIdentifier: String) async -> ApplicationLocation? {
        guard let app = await applications().first(where: { $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame }) else {
            return nil
        }
        return ApplicationLocation(name: app.name, bundleIdentifier: app.bundleIdentifier, bundlePath: app.bundlePath, dataPath: app.dataPath)
    }

    public func decorations(in directory: String, entries: [(name: String, isDirectory: Bool)]) async -> [String: FolderDecoration] {
        guard isEnabled, ApplicationFolderDecorations.decorates(directory, entries: entries) else { return [:] }
        let apps = await applications()
        guard !Task.isCancelled else { return [:] }
        let access = local.access
        return await ApplicationFolderDecorations.load(in: directory, entries: entries, apps: apps) { path in
            let descriptor = try await access.open(path, flags: O_RDONLY)
            return try await Task.detached { try DescriptorIO.readAndClose(descriptor, limit: 64 * 1024) }.value
        }
    }

    public func decorationLookup() async -> (String) -> FolderDecoration? {
        guard isEnabled else { return { _ in nil } }
        return await ApplicationFolderDecorations.lookup(for: applications())
    }

    public func manifest(ofPackageAt url: URL) async throws -> PackageManifest {
        let manifest = try await IPAInstaller.manifest(ofIPAAt: url)
        return PackageManifest(bundleIdentifier: manifest.bundleID, displayName: manifest.displayName)
    }

    public func install(packageAt url: URL) async -> InstallOutcome {
        let outcome = await IPAInstaller.install(ipaAt: url, packageType: "Developer")
        if outcome == .installed { catalogChanged() }
        return outcome
    }

    public func catalogChanged() {
        catalog = nil
        for continuation in changeSubscribers.values { continuation.yield(()) }
    }

    public func changes() -> AsyncStream<Void> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            changeSubscribers[token] = continuation
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.changeSubscribers[token] = nil } }
            continuation.yield(())
        }
    }

    public func sidebarUpdates() -> AsyncStream<BackendSidebar> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            subscribers[token] = continuation
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.subscribers[token] = nil } }
            continuation.yield(sidebar())
        }
    }

    public func sidebar() -> BackendSidebar {
        guard isEnabled else { return .empty }
        return BackendSidebar(places: [SidebarRow(id: "root", location: root.location, path: nil, kind: .root)])
    }

    private func update(_ change: (inout ApplicationPreferences) -> Void) {
        var next = preferences
        change(&next)
        guard next != preferences else { return }
        do {
            try storage.save(next)
            preferences = next
        } catch {
            FilaLog.error("application preferences not saved: \(error)")
        }
    }

    private func publish() {
        let snapshot = sidebar()
        for continuation in subscribers.values { continuation.yield(snapshot) }
    }
}
