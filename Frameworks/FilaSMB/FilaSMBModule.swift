import FilaCore
import Foundation
import UIKit

@objc(FilaSMBModule)
public final class FilaSMBModule: NSObject, BackendModule {
    @MainActor private var host: (any BackendHost)?
    @MainActor private(set) var store: SMBProfileStore?
    @MainActor private var backends: [BackendID: SMBBackend] = [:]

    override public required init() {
        super.init()
    }

    public func register(with registration: BackendRegistration) throws {
        let host = registration.host
        self.host = host
        let store = SMBProfileStore(
            storage: UserDefaultsStorage<SMBProfileList>(defaults: host.defaults, key: SMBProfileList.storageKey),
            credentials: host.credentials,
        )
        self.store = store
        if let failure = store.loadFailure {
            throw BackendModuleError.registration("saved SMB shares unreadable: \(failure)")
        }
        for profile in store.profiles {
            try registration.route(profile.backendID) { [weak self] in self?.screen(for: $0) }
        }
        registration.backends { [weak self] resolver in
            guard let self else { return [] }
            return store.profiles.map { profile -> any Backend in
                let backend = self.makeBackend(profile, host: resolver.host)
                self.backends[backend.id] = backend
                return backend
            }
        }
        registration.connectionSetup(
            title: String(localized: "SMB Share", bundle: SMBBackend.bundle),
            listTitle: String(localized: "SMB Shares", bundle: SMBBackend.bundle),
            owns: { [weak self] in self?.backends[$0] != nil },
            makeScreen: { [weak self] id in
                guard let self else { return nil }
                return UINavigationController(rootViewController: SMBConnectionViewController(module: self, existing: id.flatMap { self.backends[$0] }))
            },
            remove: { [weak self] in try self?.remove($0) },
        )
    }

    @MainActor
    private func makeBackend(_ profile: SMBProfile, host: any BackendHost) -> SMBBackend {
        SMBBackend(
            profile: profile,
            storage: UserDefaultsStorage<FileBackendPreferences>(defaults: host.defaults, key: profile.preferencesKey),
            credentials: host.credentials,
        )
    }

    @MainActor
    private func screen(for location: BackendLocation) -> AnyObject? {
        guard let backend = backends[location.backend], let path = try? ServicePath(location.item) else { return nil }
        return FileServiceBrowserViewController(backend: backend, path: path)
    }

    @MainActor
    @discardableResult
    func save(_ profile: SMBProfile, password: String??, replacing previous: SMBBackend?) async throws -> SMBBackend {
        guard let host, let store else { throw ModuleNotRegistered() }
        if let previous, previous.profile.id == profile.id {
            try store.save(profile, password: password)
            await previous.update(profile: profile)
            return previous
        }
        // Write and register the new entry before retiring the old one so a failure leaves the existing share intact.
        try store.save(profile, password: password)
        let backend = makeBackend(profile, host: host)
        do {
            try host.addBackend(backend) { [weak self] in self?.screen(for: $0) }
        } catch {
            try? store.remove(profile.id)
            throw error
        }
        backends[backend.id] = backend
        if let previous {
            do { try remove(previous.id) } catch {
                FilaLog.warning("smb: the entry \(previous.id) was replaced but could not be removed: \(error)")
            }
        }
        return backend
    }

    @MainActor
    func remove(_ id: BackendID) throws {
        guard let host, let store, let backend = backends[id] else { return }
        try store.remove(backend.profile.id)
        host.defaults.removeObject(forKey: backend.profile.preferencesKey)
        backends[id] = nil
        host.removeBackend(id)
        Task { await backend.disconnect() }
    }

    struct ModuleNotRegistered: Error {}
}
