import FilaBackendKit
import FilaLog
import Foundation
import SMBClient

actor SMBConnection {
    struct Configuration: Sendable {
        var host: String
        var port: Int
        var share: String
        var domain: String?
        var username: String?
        var password: String?
    }

    struct Handle: @unchecked Sendable {
        let client: SMBClient
        let fileId: Data
        let size: UInt64
    }

    nonisolated let configuration: Configuration
    nonisolated let connectTimeout: TimeInterval
    private(set) var requestTimeout: TimeInterval
    nonisolated let cancellationGrace: TimeInterval

    private var client: SMBClient?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var lostHandlers: [UUID: @Sendable (SMBError) -> Void] = [:]

    init(
        configuration: Configuration,
        connectTimeout: TimeInterval = 20,
        requestTimeout: TimeInterval = 30,
        cancellationGrace: TimeInterval = 2,
    ) {
        self.configuration = configuration
        self.connectTimeout = connectTimeout
        self.requestTimeout = requestTimeout
        self.cancellationGrace = cancellationGrace
    }

    func setRequestTimeout(_ timeout: TimeInterval) { requestTimeout = timeout }

    func onSessionLost(_ handler: @escaping @Sendable (SMBError) -> Void) -> UUID {
        let token = UUID()
        lostHandlers[token] = handler
        return token
    }

    func installLostHandler(_ token: UUID, _ handler: @escaping @Sendable (SMBError) -> Void) {
        if lostHandlers[token] == nil { lostHandlers[token] = handler }
    }

    func removeLostHandler(_ token: UUID) { lostHandlers[token] = nil }

    nonisolated func closeHandle(_ handle: Handle) async {
        _ = try? await Task.detached { [self] in
            try await perform("close", on: handle) { try await $0.session.close(fileId: handle.fileId) }
        }.value
    }

    func close() {
        guard let client else { return }
        self.client = nil
        client.session.disconnect()
    }

    func perform<T: Sendable>(
        _ operation: String, path: String? = nil, _ body: @escaping @Sendable (SMBClient) async throws -> T,
    ) async throws -> T {
        try Task.checkCancellation()
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        let client = try await connectedClient()
        return try await run(operation, path: path, timeout: requestTimeout, on: client) { try await body(client) }
    }

    func perform<T: Sendable>(
        _ operation: String, on handle: Handle, path: String? = nil, _ body: @escaping @Sendable (SMBClient) async throws -> T,
    ) async throws -> T {
        try Task.checkCancellation()
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard let client, client === handle.client else { throw SMBError.disconnected }
        return try await run(operation, path: path, timeout: requestTimeout, on: client) { try await body(client) }
    }

    private func connectedClient() async throws -> SMBClient {
        if let client { return client }
        let configuration = configuration
        let client = try Self.client(for: configuration)
        do {
            try await run("connect", path: nil, timeout: connectTimeout, on: client) {
                try await client.login(
                    username: configuration.isGuest ? nil : configuration.username,
                    password: configuration.isGuest ? nil : configuration.password,
                    domain: configuration.domain?.isEmpty == false ? configuration.domain : nil,
                )
                try await client.connectShare(configuration.share)
            }
        } catch let error as SMBError {
            client.session.disconnect()
            switch error {
            case .shareNotFound, .notFound: throw SMBError.shareNotFound(configuration.share)
            default: throw error
            }
        }
        client.onDisconnected = { [weak self, weak client] error in
            guard let client else { return }
            Task { await self?.sessionDropped(client, error: error) }
        }
        self.client = client
        FilaLog.info("smb: connected to \(configuration.host):\(configuration.port)/\(configuration.share)")
        return client
    }

    private static func client(for configuration: Configuration) throws -> SMBClient {
        guard (1 ... 65535).contains(configuration.port) else {
            throw SMBError.connectionFailed(reason: "port \(configuration.port) is out of range")
        }
        return SMBClient(host: configuration.host, port: configuration.port)
    }

    private enum Outcome<T: Sendable>: Sendable { case value(T), failed(Error), timedOut }

    func run<T: Sendable>(
        _ operation: String, path: String?, timeout: TimeInterval, on client: SMBClient,
        _ body: @escaping @Sendable () async throws -> T,
    ) async throws -> T {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: Outcome<T>.self) { group in
            group.addTask {
                do { return try await .value(body()) } catch { return .failed(error) }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return .timedOut
            }
            var first: Outcome<T>?
            do {
                first = try await group.next()
            } catch {
                let grace = Task.detached { [cancellationGrace] in
                    try await Task.sleep(nanoseconds: UInt64(min(cancellationGrace, timeout) * 1_000_000_000))
                }
                group.addTask { _ = try? await grace.value; return .timedOut }
                first = try? await group.next()
                grace.cancel()
                if case .timedOut? = first {
                    retire(client, reason: .disconnected, announce: false)
                    group.cancelAll()
                    await group.drain()
                    throw CancellationError()
                }
            }
            switch first {
            case let .value(value):
                group.cancelAll()
                await group.drain()
                return value
            case let .failed(error):
                group.cancelAll()
                await group.drain()
                let mapped = SMBError.map(error, path: path, operation: operation)
                if mapped.retiresSession { retire(client, reason: mapped, announce: true) }
                throw mapped
            case .timedOut:
                let failure = SMBError.timedOut(operation: operation)
                retire(client, reason: failure, announce: true)
                group.cancelAll()
                await group.drain()
                FilaLog.warning("smb: \(operation) timed out after \(Int(timeout))s; session retired")
                throw failure
            case nil:
                throw SMBError.disconnected
            }
        }
    }

    private func retire(_ client: SMBClient, reason: SMBError, announce: Bool) {
        client.session.disconnect()
        guard self.client === client else { return }
        self.client = nil
        if announce {
            for handler in lostHandlers.values { handler(reason) }
        }
    }

    private func sessionDropped(_ client: SMBClient, error: Error) {
        guard self.client === client else { return }
        let mapped = SMBError.map(error, path: nil, operation: "session")
        FilaLog.warning("smb: session to \(configuration.host) dropped: \(error)")
        retire(client, reason: mapped.retiresSession ? mapped : .disconnected, announce: true)
    }

    static func listShares(_ configuration: Configuration, timeout: TimeInterval = 20) async throws -> [String] {
        let connection = SMBConnection(configuration: configuration, connectTimeout: timeout, requestTimeout: timeout)
        let client = try Self.client(for: configuration)
        defer { client.session.disconnect() }
        return try await connection.run("list shares", path: nil, timeout: timeout, on: client) {
            try await client.login(
                username: configuration.isGuest ? nil : configuration.username,
                password: configuration.isGuest ? nil : configuration.password,
                domain: configuration.domain?.isEmpty == false ? configuration.domain : nil,
            )
            let shares = try await client.listShares()
            _ = try? await client.logoff()
            return shares
                .filter { $0.type.rawValue & 0x0FFF_FFFF == Share.ShareType.diskTree.rawValue && !$0.name.hasSuffix("$") }
                .map(\.name)
        }
    }

    private func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

extension SMBConnection.Configuration {
    var isGuest: Bool { username?.isEmpty != false }
}

private extension ThrowingTaskGroup {
    mutating func drain() async {
        while true {
            do { guard try await next() != nil else { return } } catch { continue }
        }
    }
}
