import FilaCore
import Foundation
import UIKit

@objc(FilaApplicationsModule)
public final class FilaApplicationsModule: NSObject, BackendModule {
    private var backend: ApplicationBackend?

    override public required init() {
        super.init()
    }

    public func register(with registration: BackendRegistration) throws {
        let host = registration.host
        try registration.provide((any ApplicationArtwork).self, ApplicationArtworkCache.shared as any ApplicationArtwork)
        let proxy = ApplicationCapabilityProxy()
        try registration.provide((any ApplicationCapability).self, proxy as any ApplicationCapability)
        try registration.route(.applications) { [weak self] location in
            guard location.isRoot, let backend = self?.backend else { return nil }
            return ApplicationListViewController(backend: backend)
        }
        registration.backends { [weak self] resolver in
            guard let local = resolver.backend(LocalFileBackend.identifier) as? LocalFileBackend else {
                host.warn("applications: no local backend to read through")
                return []
            }
            let backend = ApplicationBackend(local: local, storage: ApplicationPreferencesDefaults(defaults: host.defaults))
            proxy.backend = backend
            self?.backend = backend
            return [backend]
        }
    }
}

@MainActor
final class ApplicationCapabilityProxy: ApplicationCapability {
    var backend: ApplicationBackend?

    var isEnabled: Bool { backend?.isEnabled ?? false }

    func locate(bundleIdentifier: String) async -> ApplicationLocation? {
        await backend?.locate(bundleIdentifier: bundleIdentifier)
    }

    func decorations(in directory: String, entries: [(name: String, isDirectory: Bool)]) async -> [String: FolderDecoration] {
        await backend?.decorations(in: directory, entries: entries) ?? [:]
    }

    func decorationLookup() async -> (String) -> FolderDecoration? {
        await backend?.decorationLookup() ?? { _ in nil }
    }

    func manifest(ofPackageAt url: URL) async throws -> PackageManifest {
        guard let backend else { throw ApplicationsUnavailable() }
        return try await backend.manifest(ofPackageAt: url)
    }

    func install(packageAt url: URL) async -> InstallOutcome {
        await backend?.install(packageAt: url) ?? .unsupported("applications backend not available")
    }

    struct ApplicationsUnavailable: Error {}
}
