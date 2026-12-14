#if canImport(XPC)
    import Dispatch
    @testable import FilaProtocol
    import Foundation
    import Testing
    import XPC

    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value
        init(_ initial: Value) { storage = initial }
        var value: Value { lock.lock(); defer { lock.unlock() }; return storage }
        func withLock<T>(_ body: (inout Value) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(&storage) }
    }

    private final class StalledPeer: @unchecked Sendable {
        private let lock = NSLock()
        private var sentMessages: [xpc_object_t] = []
        private var barriers: [() -> Void] = []

        var sent: [xpc_object_t] { lock.lock(); defer { lock.unlock() }; return sentMessages }
        var waitingBarriers: Int { lock.lock(); defer { lock.unlock() }; return barriers.count }

        func pacer() -> XPCEventPacer {
            XPCEventPacer(
                send: { [self] message in lock.lock(); sentMessages.append(message); lock.unlock() },
                barrier: { [self] block in lock.lock(); barriers.append(block); lock.unlock() },
            )
        }

        func drain() {
            lock.lock(); let pending = barriers; barriers.removeAll(); lock.unlock()
            pending.forEach { $0() }
        }
    }

    private func message(_ value: UInt64) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(message, "n", value)
        return message
    }

    private func values(_ messages: [xpc_object_t]) -> [UInt64] { messages.map { xpc_dictionary_get_uint64($0, "n") } }

    private func settle(until condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    // Dedicated thread so blocking `sendInOrder` does not starve the Swift cooperative pool.
    private func onThread(_ body: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        Task { await withCheckedContinuation { c in Thread { body(); c.resume() }.start() } }
    }

    @Suite("Unsolicited messages to a peer that stopped reading", .serialized)
    struct XPCEventPacerTests {
        @Test
        func `Progress to a stalled peer is one message in flight and one waiting, however long it runs`() async {
            let peer = StalledPeer()
            let pacer = peer.pacer()
            for value in 1 ... 6000 { pacer.sendLatest(message(UInt64(value))) }
            #expect(values(peer.sent) == [1])
            peer.drain()
            await settle { peer.sent.count == 2 }
            #expect(values(peer.sent) == [1, 6000])
        }

        @Test
        func `Completion is always sent, and nothing superseded follows it`() async {
            let peer = StalledPeer()
            let pacer = peer.pacer()
            pacer.sendLatest(message(1))
            pacer.sendLatest(message(2))
            pacer.finish(message(99))
            #expect(values(peer.sent) == [1, 99])
            peer.drain()
            await settle { peer.waitingBarriers == 0 }
            try? await Task.sleep(nanoseconds: 50_000_000)
            #expect(values(peer.sent) == [1, 99])
        }

        @Test
        func `A search batch waits for the last message to leave instead of piling up`() async {
            let peer = StalledPeer()
            let pacer = peer.pacer()
            pacer.sendLatest(message(1))
            let delivered = onThread { pacer.sendInOrder(message(2)) { false } }
            try? await Task.sleep(nanoseconds: 300_000_000)
            #expect(values(peer.sent) == [1])
            peer.drain()
            await delivered.value
            #expect(values(peer.sent) == [1, 2])
        }

        @Test
        func `A waiting batch lets go when its job is cancelled`() async {
            let peer = StalledPeer()
            let pacer = peer.pacer()
            pacer.sendLatest(message(1))
            let cancelled = Locked(false)
            let delivered = onThread { pacer.sendInOrder(message(2)) { cancelled.value } }
            try? await Task.sleep(nanoseconds: 200_000_000)
            cancelled.withLock { $0 = true }
            await delivered.value
            #expect(values(peer.sent) == [1])
        }

        @Test
        func `A waiting batch polls at its interval, however many messages left before it`() async {
            let peer = StalledPeer()
            let pacer = peer.pacer()
            for value in 1 ... 500 {
                pacer.sendLatest(message(UInt64(value)))
                peer.drain()
                await settle { peer.waitingBarriers == 0 }
            }
            pacer.sendLatest(message(1000))
            let looks = Locked(0)
            let cancelled = Locked(false)
            let started = Date()
            let waiting = onThread {
                pacer.sendInOrder(message(2000)) {
                    looks.withLock { $0 += 1 }
                    return cancelled.value
                }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            cancelled.withLock { $0 = true }
            await waiting.value
            let intervals = Date().timeIntervalSince(started) / 0.1
            #expect(Double(looks.value) <= intervals + 3, "\(looks.value) looks in \(intervals) intervals")
            #expect(looks.value < 500)
        }

        @Test
        func `Over a real connection the messages arrive in order and completion arrives last`() async throws {
            let queue = DispatchQueue(label: "wiki.qaq.fila.tests.pacer")
            let listener = xpc_connection_create(nil, queue)
            let received = Locked<[UInt64]>([])
            let serverSide = Locked<xpc_connection_t?>(nil)
            xpc_connection_set_event_handler(listener) { peer in
                guard xpc_get_type(peer) == FilaXPC.typeConnection else { return }
                xpc_connection_set_event_handler(peer) { _ in }
                xpc_connection_activate(peer)
                serverSide.withLock { $0 = peer }
            }
            xpc_connection_activate(listener)
            let client = xpc_connection_create_from_endpoint(xpc_endpoint_create(listener))
            xpc_connection_set_event_handler(client) { message in
                guard xpc_get_type(message) == FilaXPC.typeDictionary else { return }
                received.withLock { $0.append(xpc_dictionary_get_uint64(message, "n")) }
            }
            xpc_connection_activate(client)
            defer { xpc_connection_cancel(client); xpc_connection_cancel(listener) }
            xpc_connection_send_message(client, message(0))
            await settle { serverSide.value != nil }
            let connection = try #require(serverSide.value)

            let pacer = XPCEventPacer(connection: connection)
            for value in 1 ... 500 { pacer.sendLatest(message(UInt64(value))) }
            pacer.sendInOrder(message(1000)) { false }
            pacer.finish(message(9999))

            await settle { received.value.last == 9999 }
            let arrived = received.value
            #expect(arrived.last == 9999)
            #expect(arrived.filter { $0 == 9999 }.count == 1)
            #expect(arrived.contains(1000))
            #expect(arrived.dropLast().allSatisfy { $0 < 9999 })
            #expect(arrived == arrived.sorted())
        }
    }
#endif
