import FilaBackendKit
import Foundation

@MainActor
final class SidebarModel {
    private var contributions: [BackendID: BackendSidebar] = [:]
    private var subscriptions: [BackendID: Task<Void, Never>] = [:]
    private var tokens: [BackendID: UUID] = [:]
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var registryTask: Task<Void, Never>?

    init(backends: [any Backend], registry: BackendRegistry? = nil) {
        for backend in backends { subscribe(backend) }
        guard let registry else { return }
        registryTask = Task { [weak self] in
            for await change in registry.changes() {
                guard let self, !Task.isCancelled else { return }
                switch change {
                case let .added(id):
                    if let backend = registry.backend(id) { add(backend) }
                case let .removed(id):
                    remove(id)
                }
            }
        }
    }

    deinit {
        registryTask?.cancel()
        subscriptions.values.forEach { $0.cancel() }
    }

    func updates() -> AsyncStream<Void> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            listeners[token] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.listeners[token] = nil }
            }
        }
    }

    func contribution(of backend: BackendID) -> BackendSidebar { contributions[backend] ?? .empty }

    private func add(_ backend: any Backend) {
        guard subscriptions[backend.id] == nil else { return }
        subscribe(backend)
        publish()
    }

    private func remove(_ id: BackendID) {
        subscriptions.removeValue(forKey: id)?.cancel()
        tokens[id] = nil
        contributions[id] = nil
        publish()
    }

    private func subscribe(_ backend: any Backend) {
        let id = backend.id
        let token = UUID()
        tokens[id] = token
        subscriptions[id] = Task { [weak self] in
            for await snapshot in backend.sidebarUpdates() {
                guard let self, !Task.isCancelled, tokens[id] == token else { return }
                contributions[id] = snapshot
                publish()
            }
        }
    }

    private func publish() { listeners.values.forEach { $0.yield(()) } }
}
