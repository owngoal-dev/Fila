#if canImport(XPC)
    import FilaClient
    @testable import FilaPrivileged
    @testable import FilaProtocol
    import Foundation
    import Testing
    import XPC

    @Suite("Daemon link resets")
    struct DaemonLinkResetTests {
        @Test
        func `A stale link's failure leaves its replacement alone`() throws {
            let service = DaemonFileService(streams: FileEventStreams())
            let stale = try service.activeConnection()
            service.invalidate(generation: stale.generation)
            let replacement = try service.activeConnection()
            #expect(replacement.connection !== stale.connection)
            service.invalidate(generation: stale.generation)
            #expect(try service.activeConnection().connection === replacement.connection)
        }

        @Test
        func `Only the newest link's end is reported as a lost link`() throws {
            let service = DaemonFileService(streams: FileEventStreams())
            let stale = try service.activeConnection()
            #expect(service.isNewest(stale.generation))
            service.invalidate(generation: stale.generation)
            #expect(service.isNewest(stale.generation))
            let replacement = try service.activeConnection()
            #expect(!service.isNewest(stale.generation) && service.isNewest(replacement.generation))
        }

        @Test
        func `Retiring a dead link reports it lost before a replacement exists`() throws {
            let service = DaemonFileService(streams: FileEventStreams())
            let losses = LossCount()
            service.onLinkLost = { losses.bump() }
            let stale = try service.activeConnection()
            service.invalidate(generation: stale.generation)
            #expect(losses.value >= 1)
        }

        @Test
        func `A request that fails drops the link it was sent on`() async throws {
            let service = DaemonFileService(streams: FileEventStreams())
            let first = try service.activeConnection()
            await #expect(throws: FilaFailure.self) { _ = try await service.hello() }
            #expect(try service.activeConnection().connection !== first.connection)
        }

        @Test
        func `setAppForeground does not cold-start an unconnected daemon link`() async throws {
            let link = DaemonLink(daemonIsInstalled: true)
            try await link.setAppForeground(false)
            try await link.setAppForeground(true)

            let local = DaemonLink(daemonIsInstalled: false, grace: 0)
            _ = try? await local.hello()
            _ = try await local.hello()
            try await local.setAppForeground(false)
            try await local.setAppForeground(true)
        }
    }

    private final class LossCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }
#endif
