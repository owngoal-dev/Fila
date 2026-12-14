import Foundation

@MainActor
public final class BackendRegistry {
    public private(set) var modules: [BackendModuleIdentity] = []
    public private(set) var backends: [any Backend] = []
    public private(set) var connectionSetups: [BackendConnectionSetup] = []

    private var entries: [any BackendModule] = []
    private var providers: [ObjectIdentifier: (module: BackendModuleIdentity, value: Any)] = [:]
    private var factories: [BackendFactory] = []
    private var routes: [BackendID: ScreenRoute] = [:]
    private var listeners: [UUID: AsyncStream<BackendRegistryChange>.Continuation] = [:]
    private var running: Set<BackendModuleIdentity> = []
    private weak var resolvingHost: (any BackendHost)?

    public init() {}

    public func provider<Provider>(_ type: Provider.Type) -> Provider? {
        providers[ObjectIdentifier(type)]?.value as? Provider
    }

    public func backend(_ id: BackendID) -> (any Backend)? { backends.first { $0.id == id } }
    public func screen(for location: BackendLocation) -> AnyObject? { routes[location.backend]?.make(location) }

    public func add(_ backend: any Backend, screen: @escaping @MainActor (BackendLocation) -> AnyObject?) throws {
        guard self.backend(backend.id) == nil, routes[backend.id] == nil else {
            throw BackendModuleError.registration("backend \(backend.id) is already registered")
        }
        backends.append(backend)
        routes[backend.id] = ScreenRoute(module: nil, make: screen)
        publish(.added(backend.id))
    }

    public func remove(_ id: BackendID) {
        guard let index = backends.firstIndex(where: { $0.id == id }) else { return }
        backends.remove(at: index)
        routes[id] = nil
        publish(.removed(id))
    }

    public func changes() -> AsyncStream<BackendRegistryChange> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            listeners[token] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.listeners[token] = nil }
            }
        }
    }

    private func publish(_ change: BackendRegistryChange) {
        for continuation in listeners.values { continuation.yield(change) }
    }

    func commit(_ registration: BackendRegistration, entry: any BackendModule) throws {
        let module = registration.module
        guard !modules.contains(module) else { throw BackendModuleError.duplicateModule(module.bundleIdentifier) }
        for (key, provider) in registration.providers {
            if let existing = providers[key] {
                throw BackendModuleError.duplicateProvider("\(provider.name) (already from \(existing.module.bundleIdentifier))")
            }
        }
        for (backend, _) in registration.routes {
            if let existing = routes[backend] {
                let owner = existing.module?.bundleIdentifier ?? "a backend added at runtime"
                throw BackendModuleError.duplicateRoute("\(backend) (already from \(owner))")
            }
        }
        modules.append(module)
        entries.append(entry)
        for (key, provider) in registration.providers { providers[key] = (module, provider.value) }
        for (backend, route) in registration.routes { routes[backend] = route }
        factories.append(contentsOf: registration.backendFactories)
        connectionSetups.append(contentsOf: registration.connectionSetups)
    }

    func resolveBackends(host: any BackendHost) {
        resolvingHost = host
        while let next = factories.first { run(next, host: host) }
        resolvingHost = nil
    }

    func resolve(_ id: BackendID) -> (any Backend)? {
        if let found = backend(id) { return found }
        guard let host = resolvingHost else { return nil }
        while let next = factories.first(where: { !running.contains($0.module) }) {
            run(next, host: host)
            if let found = backend(id) { return found }
        }
        return nil
    }

    private func run(_ factory: BackendFactory, host: any BackendHost) {
        factories.removeAll { $0.id == factory.id }
        running.insert(factory.module)
        defer { running.remove(factory.module) }
        let produced: [any Backend]
        do {
            produced = try factory.make(BackendResolver(host: host, registry: self))
        } catch {
            host.warn("backend failed to bootstrap: \(factory.module): \(error)")
            return
        }
        for backend in produced {
            if let existing = backends.first(where: { $0.id == backend.id }) {
                host.warn("backend failed to bootstrap: \(factory.module): backend \(backend.id) duplicates one already registered as \(type(of: existing))")
                continue
            }
            backends.append(backend)
        }
    }
}

public enum BackendRegistryChange: Sendable, Equatable {
    case added(BackendID)
    case removed(BackendID)
}
