import FilaLog
import FilaProtocol
import Foundation
import Network
import NIOCore
import NIOHTTP1
import NIOTransportServices

public final class WebDAVServer: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var port: UInt16
        public var username: String
        public var password: String
        public var root: String
        public var advertisesBonjour: Bool
        public var serviceName: String
        public var webRoot: URL?
        public var typeIcon: (@Sendable (_ name: String, _ isDirectory: Bool) async -> Data?)?

        public init(
            port: UInt16,
            username: String,
            password: String,
            root: String = "/",
            advertisesBonjour: Bool = true,
            serviceName: String = "Fila",
            webRoot: URL? = nil,
            typeIcon: (@Sendable (_ name: String, _ isDirectory: Bool) async -> Data?)? = nil,
        ) {
            self.port = port
            self.username = username
            self.password = password
            self.root = root
            self.advertisesBonjour = advertisesBonjour
            self.serviceName = serviceName
            self.webRoot = webRoot
            self.typeIcon = typeIcon
        }
    }

    public enum Status: Sendable, Equatable {
        case stopped, starting
        case running(port: UInt16)
        case failed(String)
    }

    public struct LogEntry: Sendable, Identifiable, Equatable {
        public let id = UUID()
        public let date: Date
        public let text: String
    }

    public enum StartFailure: Error, Equatable {
        case passwordRequired, invalidPort
    }

    static let connectionLimit = 32
    static let logLimit = 200

    private struct Slot {
        let channel: Channel
        let order: UInt64
        var signedIn = false
    }

    private let service: RemoteFileService
    private let ioTimeout: TimeAmount
    private static let eventLoops = NIOTSEventLoopGroup(loopCount: 1, defaultQoS: .utility)
    private let lock = NSLock()
    private var listener: NWListener?
    private var listenerChannel: Channel?
    private var connections: [ObjectIdentifier: Slot] = [:]
    private var acceptedCount: UInt64 = 0
    private var generation = UUID()
    private var storedStatus: Status = .stopped
    private var storedLog: [LogEntry] = []

    public var onChange: (@Sendable () -> Void)?

    public convenience init(service: RemoteFileService) {
        self.init(service: service, ioTimeout: .seconds(HTTPConnection.readTimeoutSeconds))
    }

    init(service: RemoteFileService, ioTimeout: TimeAmount) {
        self.service = service
        self.ioTimeout = ioTimeout
    }

    deinit {
        listenerChannel?.close(promise: nil)
        for slot in connections.values { slot.channel.close(promise: nil) }
    }

    public var status: Status { lock.lock(); defer { lock.unlock() }; return storedStatus }
    public var log: [LogEntry] { lock.lock(); defer { lock.unlock() }; return storedLog }
    public var isRunning: Bool { if case .running = status { true } else { false } }

    public func start(_ configuration: Configuration) throws {
        guard !configuration.password.isEmpty else { throw StartFailure.passwordRequired }
        guard let port = NWEndpoint.Port(rawValue: configuration.port) else { throw StartFailure.invalidPort }

        stop()

        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.allowLocalEndpointReuse = true
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 30
        }

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: port)
        } catch {
            set(status: .failed(error.localizedDescription))
            throw error
        }
        if configuration.advertisesBonjour {
            listener.service = NWListener.Service(name: configuration.serviceName, type: "_webdav._tcp")
        }

        let run = UUID()
        let nonces = DigestNonces()
        lock.lock()
        generation = run
        self.listener = listener
        storedStatus = .starting
        lock.unlock()
        onChange?()

        NIOTSListenerBootstrap(group: Self.eventLoops)
            .serverChannelInitializer { [weak self] channel in
                guard let self else { return channel.eventLoop.makeFailedFuture(HTTPFailure.closed) }
                lock.lock(); defer { self.lock.unlock() }
                guard generation == run, self.listener != nil else {
                    return channel.eventLoop.makeFailedFuture(HTTPFailure.closed)
                }
                listenerChannel = channel
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .childChannelOption(NIOTSChannelOptions.maximumReceiveLength, value: HTTPConnection.chunkByteCount)
            .childChannelOption(
                ChannelOptions.writeBufferWaterMark,
                value: .init(low: HTTPConnection.chunkByteCount, high: 2 * HTTPConnection.chunkByteCount),
            )
            .childChannelInitializer { [weak self] channel in
                guard let self else { return channel.eventLoop.makeFailedFuture(HTTPFailure.closed) }
                return channel.eventLoop.makeCompletedFuture {
                    try self.accept(channel, run: run, configuration: configuration, nonces: nonces)
                }
            }
            .withNWListener(listener)
            .whenComplete { [weak self] result in
                guard let self else {
                    if case let .success(channel) = result { channel.close(promise: nil) }
                    return
                }
                lock.lock()
                guard generation == run, self.listener != nil else {
                    lock.unlock()
                    if case let .success(channel) = result { channel.close(promise: nil) }
                    return
                }
                switch result {
                case let .success(channel):
                    listenerChannel = channel
                    let activePort = listener.port?.rawValue ?? configuration.port
                    storedStatus = .running(port: activePort)
                    lock.unlock()
                    channel.closeFuture.whenComplete { [weak self] _ in self?.listenerClosed(run: run) }
                    note("Sharing started on port \(activePort).")
                case let .failure(error):
                    self.listener = nil
                    listenerChannel = nil
                    storedStatus = .failed(error.localizedDescription)
                    lock.unlock()
                    note("Sharing stopped unexpectedly. Start sharing again.")
                }
                onChange?()
            }
    }

    public func stop() {
        lock.lock()
        generation = UUID()
        let channel = listenerChannel
        let open = connections.values.map(\.channel)
        listener = nil
        listenerChannel = nil
        connections.removeAll()
        let wasRunning = storedStatus != .stopped
        storedStatus = .stopped
        lock.unlock()
        channel?.close(promise: nil)
        for connection in open { connection.close(promise: nil) }
        if wasRunning { note("Sharing stopped.") }
        onChange?()
    }

    private func listenerClosed(run: UUID) {
        lock.lock()
        guard generation == run else { lock.unlock(); return }
        generation = UUID()
        listener = nil
        listenerChannel = nil
        let open = connections.values.map(\.channel)
        connections.removeAll()
        storedStatus = .failed("Sharing stopped unexpectedly. Start sharing again.")
        lock.unlock()
        for channel in open { channel.close(promise: nil) }
        onChange?()
    }

    public func clearLog() {
        lock.lock(); storedLog.removeAll(); lock.unlock()
        onChange?()
    }

    private func accept(_ channel: Channel, run: UUID, configuration: Configuration, nonces: DigestNonces) throws {
        lock.lock()
        var accepted = generation == run && listener != nil
        var evicted: Channel?
        if accepted, connections.count >= Self.connectionLimit {
            if let oldest = connections.filter({ !$0.value.signedIn }).min(by: { $0.value.order < $1.value.order }) {
                connections[oldest.key] = nil
                evicted = oldest.value.channel
            } else {
                accepted = false
            }
        }
        if accepted {
            acceptedCount &+= 1
            connections[ObjectIdentifier(channel)] = Slot(channel: channel, order: acceptedCount)
        }
        lock.unlock()
        evicted?.close(promise: nil)
        guard accepted else { throw HTTPFailure.closed }
        channel.closeFuture.whenComplete { [weak self] _ in self?.forget(channel) }

        var limits = NIOHTTPDecoderLimitConfiguration()
        limits.maxHeaderFieldSize = HTTPConnection.maximumHeadByteCount
        limits.maxHeaderListSize = HTTPConnection.maximumHeadByteCount
        limits.maxHeaderFieldCount = 100
        try channel.pipeline.syncOperations.configureHTTPServerPipeline(
            withPipeliningAssistance: false, withEncoderConfiguration: .init(), withDecoderLimitConfiguration: limits,
        )
        let conversation = try NIOAsyncChannel<HTTPServerRequestPart, Never>(
            wrappingChannelSynchronously: channel,
            configuration: .init(backPressureStrategy: .init(lowWatermark: 2, highWatermark: 4)),
        )
        let peer = channel.remoteAddress?.ipAddress ?? "A device"
        note("\(peer) connected.")
        let handler = WebDAVHandler(
            service: service, configuration: configuration, nonces: nonces,
            log: { [weak self] line in self?.note("\(peer) \(line)") },
            signedIn: { [weak self] in self?.signedIn(channel) },
        )
        let ioTimeout = ioTimeout
        Task {
            try? await conversation.executeThenClose { inbound, _ in
                await handler.serve(HTTPConnection(inbound: inbound, channel: channel, ioTimeout: ioTimeout))
            }
        }
    }

    private func forget(_ channel: Channel) {
        lock.lock(); connections.removeValue(forKey: ObjectIdentifier(channel)); lock.unlock()
    }

    private func signedIn(_ channel: Channel) {
        lock.lock(); connections[ObjectIdentifier(channel)]?.signedIn = true; lock.unlock()
    }

    private func set(status: Status) {
        if case let .failed(reason) = status { FilaLog.error("webdav listener failed: \(reason)") }
        lock.lock(); storedStatus = status; lock.unlock()
        onChange?()
    }

    func note(_ text: String) {
        FilaLog.info("webdav \(text)")
        lock.lock()
        storedLog.append(LogEntry(date: Date(), text: text))
        if storedLog.count > Self.logLimit { storedLog.removeFirst(storedLog.count - Self.logLimit) }
        lock.unlock()
        onChange?()
    }
}
