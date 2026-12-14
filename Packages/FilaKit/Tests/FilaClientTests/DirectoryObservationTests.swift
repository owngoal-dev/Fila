import FilaBackendKit
@testable import FilaClient
import Foundation
import Testing

@Suite("Directory observation")
@MainActor
struct DirectoryObservationTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Double = 1, calls = 0
        func tick() { lock.withLock { value += 1 } }
        func read() -> Double { lock.withLock { calls += 1; return value } }
        var reads: Int { lock.withLock { calls } }
        func reached(_ count: Int, within seconds: Double = 10) async -> Bool { await eventually(within: seconds) { self.reads >= count } }
    }

    private final class Hints: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var task: Task<Void, Never>?
        var count: Int { lock.withLock { value } }

        init(_ stream: AsyncThrowingStream<Void, Error>) {
            task = Task { [weak self] in
                do {
                    for try await _ in stream {
                        guard let self else { return }
                        lock.withLock { self.value += 1 }
                    }
                } catch {}
            }
        }

        func hinted(after: Int, within seconds: Double = 10) async -> Bool { await eventually(within: seconds) { self.count > after } }
        func quiet(for seconds: Double) async -> Bool {
            let before = count
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return count == before
        }

        deinit { task?.cancel() }
    }

    @Test
    func `A subscription yields once at start, then only when hinted`() async {
        let observation = DirectoryObservation(interval: 3600), clock = Clock()
        let hints = Hints(observation.subscribe("/tmp/a") { clock.read() })
        #expect(await hints.hinted(after: 0) && observation.subscriberCount == 1)

        observation.invalidate(["/tmp/b"]); observation.invalidate(["/tmp/a/child"])
        #expect(await hints.quiet(for: 0.1))

        let before = hints.count
        observation.invalidate(["/tmp/a"]); observation.invalidate(["/tmp"]); observation.invalidate(["/"])
        #expect(await hints.hinted(after: before))
        #expect(await hints.quiet(for: 0.1))
        #expect(hints.count <= before + 3)
    }

    @Test
    func `Cancelling removes the subscriber; the last one releases the watch`() async throws {
        let observation = DirectoryObservation(interval: 3600), clock = Clock()
        let one = Task { for try await _ in observation.subscribe("/tmp/a", stat: { clock.read() }) {} }
        let two = Task { for try await _ in observation.subscribe("/tmp/a", stat: { clock.read() }) {} }
        #expect(await eventually { observation.subscriberCount == 2 })
        #expect(observation.watchedDirectories == ["/tmp/a"])
        one.cancel()
        #expect(await eventually { observation.subscriberCount == 1 })
        #expect(observation.watchedDirectories == ["/tmp/a"])
        two.cancel()
        #expect(await eventually { observation.subscriberCount == 0 })
        #expect(observation.watchedDirectories.isEmpty)
    }

    @Test
    func `Polling baselines at once, hints only when the modification time moves, and not while paused`() async throws {
        let observation = DirectoryObservation(interval: 0.02), clock = Clock()
        let hints = Hints(observation.subscribe("/tmp/a") { clock.read() })
        #expect(await hints.hinted(after: 0))
        #expect(await clock.reached(2))
        #expect(await hints.quiet(for: 0.1))

        var count = hints.count
        clock.tick()
        #expect(await hints.hinted(after: count))
        #expect(await hints.quiet(for: 0.1))

        count = hints.count
        clock.tick()
        observation.invalidate(["/tmp/a"])
        #expect(await hints.hinted(after: count))
        #expect(await hints.quiet(for: 0.15))

        observation.setPaused(true)
        var reads = clock.reads
        for _ in 0 ..< 200 {
            try await Task.sleep(nanoseconds: 50_000_000)
            guard clock.reads != reads else { break }
            reads = clock.reads
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(clock.reads == reads)

        count = hints.count
        observation.setPaused(false)
        #expect(await hints.hinted(after: count))
        #expect(await clock.reached(reads + 1))
    }

    @Test
    func `The adapter's changes(in:) resolves the directory and reports a real modification`() async throws {
        let scratch = LocalScratch()
        scratch.directory("watched")
        let adapter = LocalFileServiceAdapter(access: LocalFileService(), rootPath: scratch.root, observation: DirectoryObservation(interval: 0.02))
        let hints = try await Hints(adapter.changes(in: ServicePath("watched")))
        #expect(await hints.hinted(after: 0))
        var times = timeval(tv_sec: 1_600_000_000, tv_usec: 0)
        utimes(scratch.path("watched"), &times)
        #expect(await hints.hinted(after: 1, within: 12))
    }

    @Test
    func `A folder opened through a link is polled at its target, not at the link`() async throws {
        let scratch = LocalScratch()
        scratch.directory("target")
        #expect(symlink("target", scratch.path("link")) == 0)
        let adapter = LocalFileServiceAdapter(access: LocalFileService(), rootPath: scratch.root, observation: DirectoryObservation(interval: 0.02))
        let hints = try await Hints(adapter.changes(in: ServicePath("link")))
        #expect(await hints.hinted(after: 0))
        scratch.file("target/new.txt")
        var times = timeval(tv_sec: 1_600_000_000, tv_usec: 0)
        utimes(scratch.path("target"), &times)
        #expect(await hints.hinted(after: 1, within: 12))
    }
}
