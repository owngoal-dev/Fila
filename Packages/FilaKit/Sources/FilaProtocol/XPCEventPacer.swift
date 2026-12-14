#if canImport(XPC)
    import Dispatch
    import XPC

    /// Bounds unsolicited XPC messages to one in flight per job so a suspended peer cannot jetsam `filad`.
    public final class XPCEventPacer: @unchecked Sendable {
        static let waitInterval: DispatchTimeInterval = .milliseconds(100)

        private let send: (xpc_object_t) -> Void
        private let barrier: (@escaping () -> Void) -> Void
        private let queue = DispatchQueue(label: "wiki.qaq.fila.daemon.events")
        private let delivered = DispatchSemaphore(value: 0)
        private var inFlight = false
        private var latest: xpc_object_t?
        private var finished = false

        public convenience init(connection: xpc_connection_t) {
            self.init(
                send: { xpc_connection_send_message(connection, $0) },
                barrier: { xpc_connection_send_barrier(connection, $0) },
            )
        }

        init(send: @escaping (xpc_object_t) -> Void, barrier: @escaping (@escaping () -> Void) -> Void) {
            self.send = send
            self.barrier = barrier
        }

        public func sendLatest(_ message: xpc_object_t) {
            queue.sync {
                guard !finished else { return }
                if inFlight { latest = message } else { transmit(message) }
            }
        }

        public func sendInOrder(_ message: xpc_object_t, stop: () -> Bool) {
            while true {
                // Drain stale signals from earlier departures before checking `inFlight`.
                while delivered.wait(timeout: .now()) == .success {}
                let sent = queue.sync { () -> Bool in
                    if finished { return true }
                    guard !inFlight else { return false }
                    transmit(message)
                    return true
                }
                if sent || stop() { return }
                _ = delivered.wait(timeout: .now() + Self.waitInterval)
            }
        }

        public func finish(_ message: xpc_object_t) {
            queue.sync {
                finished = true
                latest = nil
                send(message)
            }
        }

        private func transmit(_ message: xpc_object_t) {
            dispatchPrecondition(condition: .onQueue(queue))
            inFlight = true
            send(message)
            // Barrier may fire synchronously on a cancelled connection; always hop back async.
            barrier { [self] in queue.async { self.departed() } }
        }

        private func departed() {
            dispatchPrecondition(condition: .onQueue(queue))
            inFlight = false
            delivered.signal()
            guard !finished, let next = latest else { return }
            latest = nil
            transmit(next)
        }
    }
#endif
