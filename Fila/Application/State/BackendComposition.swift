import FilaBackendKit
import FilaFileOps
import FilaLog
import Foundation

@MainActor
enum BackendComposition {
    private(set) static var registry = BackendRegistry()
    static let host = AppBackendHost()
    static let sidebar = SidebarModel(backends: backends, registry: registry)

    static var backends: [any Backend] {
        let local = FileSession.shared.local
        return [local] + registry.backends.filter { $0 !== local }
    }

    static var fileBackends: [any FileBackend] { backends.compactMap { $0 as? any FileBackend } }

    static func bootstrap() {
        FilaLog.start(.app)
        FilaLog.minimumLevel = LogPreferences.level
        guard let version = BackendHostVersion(bundle: .main) else {
            FilaLog.error("backend discovery skipped: the app bundle carries no version")
            return
        }
        registry = BackendModuleDiscovery.bootstrap(BackendModuleDiscovery.embeddedCandidates(), hostVersion: version, host: host)
        FilaLog.info("backend modules: \(registry.modules.map(\.bundleIdentifier).joined(separator: ", "))")
    }
}

@MainActor
final class AppBackendHost: BackendHost {
    let defaults = UserDefaults.standard
    let credentials: any CredentialStore = KeychainCredentialStore()

    func log(_ message: String) { FilaLog.info(message) }
    func warn(_ message: String) { FilaLog.warning(message) }

    func addBackend(_ backend: any Backend, screen: @escaping @MainActor (BackendLocation) -> AnyObject?) throws {
        try BackendComposition.registry.add(backend, screen: screen)
        FilaLog.info("backend added: \(backend.id)")
    }

    func removeBackend(_ id: BackendID) {
        BackendComposition.registry.remove(id)
        FilaLog.info("backend removed: \(id)")
    }

    var inboxDirectory: String? {
        if let identifier = Bundle.main.object(forInfoDictionaryKey: "FilaAppGroupIdentifier") as? String,
           let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier),
           let inbox = try? SharedInbox.directory(in: group)
        {
            return inbox.path
        }
        let inbox = NSHomeDirectory() + "/Documents/Inbox"
        try? FileManager.default.createDirectory(atPath: inbox, withIntermediateDirectories: true)
        return inbox
    }
}
