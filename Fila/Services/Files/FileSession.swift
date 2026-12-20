import FilaBackendKit
import FilaClient
import FilaFileOps
import FilaLog
import FilaProtocol
import Foundation

@MainActor
final class FileSession {
    static let shared = FileSession()

    static let trashStateChanged = Notification.Name("wiki.qaq.fila.trashStateChanged")

    let local: LocalFileBackend
    let link: any LocalFileAccess
    let terminalAccess: (any TerminalAccess)?
    private(set) lazy var operations = OperationCenter(session: self)
    private(set) var hello: LocalHello?
    private(set) var trashHasItems = false

    private var handshake: Task<LocalHello, Never>?
    private var trashProbe: Task<Void, Never>?
    private let temporaryIdentifier = UUID().uuidString
    private var temporaryPreparation: Task<URL, Error>?
    private var temporaryWorkspace: URL?

    private init() {
        let registry = BackendComposition.registry
        if let backend = registry.backends.lazy.compactMap({ $0 as? LocalFileBackend }).first {
            local = backend
        } else {
            FilaLog.error("no local backend registered; file operations run in this process")
            local = LocalFileBackend(
                access: LocalFileService(),
                storage: LocalPreferencesDefaults(),
                environment: .init(inboxDirectory: BackendComposition.host.inboxDirectory),
            )
        }
        link = local.access
        terminalAccess = registry.provider(PrivilegedFileAccess.self)
        do { try local.setRecordsVisits(AppPreferences.shared.recordsRecents) }
        catch { FilaLog.error("history policy not applied: \(error)") }
        NotificationCenter.default.addObserver(forName: .filaJobFinished, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshTrashState() }
        }
    }

    @discardableResult
    func ready() async -> LocalHello {
        if let handshake { return await handshake.value }
        let task = Task { () -> LocalHello in
            while true {
                if let hello = await self.shakeHands() { return hello }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        handshake = task
        return await task.value
    }

    func ready(within seconds: Double) async -> LocalHello? {
        if let hello { return hello }
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if let hello = await shakeHands() { return hello }
            try? await Task.sleep(nanoseconds: 250_000_000)
        } while Date() < deadline
        return nil
    }

    private func shakeHands() async -> LocalHello? {
        guard let answer = try? await link.hello() else {
            FilaLog.verbose("daemon not up yet")
            return nil
        }
        FilaLog.info(
            answer.isPrivileged
                ? "daemon reached, protocol \(answer.protocolVersion), root \"\(answer.installRoot)\""
                : "no daemon installed; file operations run in this process",
        )
        hello = answer
        BrowserTabStore.noteHandshake()
        local.handshakeLanded(answer)
        if handshake == nil {
            handshake = Task { answer }
        }
        refreshTrashState()
        return answer
    }

    func refreshTrashState() {
        guard let path = trashDirectory else {
            if trashHasItems {
                trashHasItems = false
                NotificationCenter.default.post(name: Self.trashStateChanged, object: nil)
            }
            return
        }
        trashProbe?.cancel()
        trashProbe = Task { [weak self] in
            guard let self else { return }
            let page = try? await perform(retryOnDisconnect: true) { link in
                let page = try await link.list(directory: path, cursor: 0)
                if page.cursor != 0 {
                    try? await link.closeDirectory(cursor: page.cursor)
                }
                return page
            }
            guard !Task.isCancelled else { return }
            let hasItems = page?.entries.isEmpty == false
            guard hasItems != trashHasItems else { return }
            trashHasItems = hasItems
            NotificationCenter.default.post(name: Self.trashStateChanged, object: nil)
        }
    }

    /// `retryOnDisconnect` is for idempotent reads only: `ECONNRESET` may mean the reply was lost after work ran.
    func perform<T>(retryOnDisconnect: Bool = false, _ body: (any LocalFileAccess) async throws -> T) async throws -> T {
        await ready()
        var attempts = retryOnDisconnect ? 3 : 0
        while true {
            do {
                return try await body(link)
            } catch let failure as FilaFailure where attempts > 0 && failure.systemError == ECONNRESET {
                attempts -= 1
                FilaLog.info("read lost to a dropped link, \(attempts) retry(ies) left")
                if attempts < 2 { try await Task.sleep(nanoseconds: 400_000_000) }
            }
        }
    }

    // MARK: - Temporary Files

    func makeTemporaryDirectory() async throws -> URL {
        try await prepareTemporaryFiles()
        try Task.checkCancellation()
        return try makeTemporaryDirectoryNow()
    }

    func makeTemporaryDirectoryNow() throws -> URL {
        guard let workspace = temporaryWorkspace else {
            Task { try? await prepareTemporaryFiles() }
            throw FilaFailure(errno: EAGAIN)
        }
        let directory = workspace.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw FilaFailure(errno: errno, path: directory.path) }
        return directory
    }

    @discardableResult
    func prepareTemporaryFiles() async throws -> URL {
        if temporaryPreparation == nil {
            temporaryPreparation = Task {
                do {
                    let workspace = try await prepareTemporaryWorkspace()
                    temporaryWorkspace = workspace
                    return workspace
                } catch {
                    temporaryPreparation = nil
                    throw error
                }
            }
        }
        return try await temporaryPreparation!.value
    }

    func cleanupTemporaryFiles() {
        temporaryPreparation?.cancel()
        temporaryWorkspace = nil
        let workspace = Self.temporaryParent.appendingPathComponent(temporaryIdentifier, isDirectory: true)
        do { try FileManager.default.removeItem(at: workspace) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
        catch { FilaLog.error("Temporary workspace cleanup failed: \(error)") }
    }

    private static var temporaryParent: URL {
        FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("wiki.qaq.fila", isDirectory: true)
    }

    private func prepareTemporaryWorkspace() async throws -> URL {
        _ = await ready()
        try Task.checkCancellation()
        let parent = Self.temporaryParent
        if mkdir(parent.path, 0o700) != 0, errno != EEXIST {
            throw FilaFailure(errno: errno, path: parent.path)
        }
        let details = try await link.details(of: parent.path)
        // Refuse an unknown directory or replacement symlink.
        guard details.node.kind == .directory, details.node.ownerID == getuid(), details.node.mode & 0o777 == 0o700,
              URL(fileURLWithPath: details.path).standardizedFileURL.path == parent.standardizedFileURL.path
        else { throw FilaFailure(code: .notPermitted, systemError: EPERM, path: parent.path) }

        let entries = try await DirectoryReader.entries(in: parent.path, session: self)
        try Task.checkCancellation()
        let stale = entries.filter { $0.kind == .directory && UUID(uuidString: $0.name) != nil }
            .map { parent.appendingPathComponent($0.name).path }
        if !stale.isEmpty {
            FilaLog.info("sweeping \(stale.count) stale workspace(s) under \(parent.path)")
            await Self.removeStaleWorkspaces(stale)
        }
        try Task.checkCancellation()
        let workspace = parent.appendingPathComponent(temporaryIdentifier, isDirectory: true)
        guard mkdir(workspace.path, 0o700) == 0 else { throw FilaFailure(errno: errno, path: workspace.path) }
        return workspace
    }

    /// Swept in-process as the app user, never as root, to avoid TOCTOU symlink redirection.
    private nonisolated static func removeStaleWorkspaces(_ paths: [String]) async {
        await Task.detached(priority: .utility) {
            let operations = FileOperations(bootstrapRoot: "")
            for path in paths {
                do { try operations.discardTemporary(path) }
                catch { FilaLog.error("stale workspace not removed, retried next launch: \(error)") }
            }
        }.value
    }

    func discardTemporary(_ path: String) async {
        do {
            let outcome = try await operations.awaitJob(JobRequest(kind: .delete, sources: [path]), kind: .delete, subtitle: path, feedback: .silent)
            if outcome.code != .success, outcome.code != .notFound { throw outcome }
        } catch { FilaLog.error("Temporary file cleanup failed at \(path): \(error)") }
    }

    // MARK: - Bytes

    func read(_ path: String, limit: Int) async throws -> Data {
        let descriptor = try await perform(retryOnDisconnect: true) { try await $0.open(path, flags: O_RDONLY) }
        return try await Task.detached { try DescriptorIO.readAndClose(descriptor, limit: limit) }.value
    }

    func stage(_ path: String) async throws -> URL {
        let directory = try await makeTemporaryDirectory()
        let target = directory.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
        do {
            let descriptor = try await perform(retryOnDisconnect: true) { try await $0.open(path, flags: O_RDONLY | O_NONBLOCK) }
            try await DescriptorIO.blocking { try DescriptorIO.copyAndClose(descriptor, to: target, isCancelled: $0) }
            return target
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    // MARK: - Local Preferences

    var lastDirectoryPath: String { local.lastDirectory.map(local.absolutePath) ?? local.rootPath }
    var favoritePaths: [String] { local.favorites.map(local.absolutePath) }
    var showsHidden: Bool { local.showsHidden }
    var sortKey: FileSortKey { local.sortKey }
    var sortAscending: Bool { local.sortAscending }
    var foldersFirst: Bool { local.foldersFirst }
    var trashDirectory: String? {
        guard let hello, hello.backend != .local(reach: .container) else { return nil }
        return local.trashDirectory(backend: hello.backend)
    }

    func setLastDirectory(_ path: String) {
        if let location = local.servicePath(forAbsolute: path) { record("last directory") { try local.setLastDirectory(location) } }
    }

    func noteVisit(directory path: String) {
        if let location = local.servicePath(forAbsolute: path) { record("visit") { try local.recordVisit(location) } }
    }

    func forgetVisit(_ path: String) {
        if let location = local.servicePath(forAbsolute: path) { record("forget visit") { try local.forgetVisit(location) } }
    }

    func recentPaths(limit: Int) -> [String] {
        Array(local.recents.prefix(limit).map { local.absolutePath($0.path) })
    }

    func isFavorite(_ path: String) -> Bool {
        local.servicePath(forAbsolute: path).map(local.isFavorite) ?? false
    }

    func favoriteName(for path: String) -> String? {
        local.servicePath(forAbsolute: path).flatMap(local.favoriteName(for:))
    }

    func setFavoriteName(_ name: String?, for path: String) {
        if let location = local.servicePath(forAbsolute: path) {
            record("favorite name") { try local.setFavoriteName(name, for: location) }
            NotificationCenter.default.post(name: .filaPreferencesChanged, object: nil)
        }
    }

    func toggleFavorite(_ path: String) {
        if let location = local.servicePath(forAbsolute: path) {
            record("favorite") { try local.setFavorite(location, included: !local.isFavorite(location)) }
        }
    }

    func setShowsHidden(_ shows: Bool) { record("hidden files") { try local.setShowsHidden(shows) } }

    func setSort(key: FileSortKey, ascending: Bool) { record("sort") { try local.setSort(key: key, ascending: ascending) } }

    func setFoldersFirst(_ foldersFirst: Bool) { record("folders first") { try local.setFoldersFirst(foldersFirst) } }

    func layout(for path: String) -> BrowserLayout {
        local.servicePath(forAbsolute: path).map(local.layout(for:)) ?? .list
    }

    func setLayout(_ layout: BrowserLayout, for path: String) {
        if let location = local.servicePath(forAbsolute: path) { record("layout") { try local.setLayout(layout, for: location) } }
    }

    private func record(_ what: String, _ change: () throws -> Void) {
        do { try change() }
        catch { FilaLog.error("\(what) not saved: \(error)") }
    }
}
