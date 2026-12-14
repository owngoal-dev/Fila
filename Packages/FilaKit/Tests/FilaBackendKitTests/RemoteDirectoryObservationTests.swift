import FilaBackendKit
import Foundation
import Testing

private final class Stamps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:], stampReads = 0
    var reads: Int { lock.withLock { stampReads } }
    func set(_ directory: String, _ value: String) { lock.withLock { values[directory] = value } }
    func stamp(_ directory: String) -> @Sendable () async throws -> String {
        { [self] in lock.withLock { stampReads += 1; return values[directory] ?? "0" } }
    }
}

private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var hints = 0, endError: Error?
    var count: Int { lock.withLock { hints } }
    var ended: Error? { lock.withLock { endError } }

    func consume(_ stream: AsyncThrowingStream<Void, Error>) -> Task<Void, Never> {
        Task {
            do { for try await _ in stream { lock.withLock { hints += 1 } } }
            catch { lock.withLock { endError = error } }
        }
    }

    // Count poll turns rather than wall clock so starved CI pools don't time out.
    func wait(for expected: Int, polls: Int = 300) async throws {
        for _ in 0 ..< polls {
            if count >= expected { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard count >= expected else { throw Timeout() }
    }

    struct Timeout: Error {}
}

@Suite("Remote directory observation")
@MainActor
struct RemoteDirectoryObservationTests {
    private func released(_ observation: RemoteDirectoryObservation, to subscribers: Int) async -> Bool {
        for _ in 0 ..< 300 {
            if observation.subscriberCount == subscribers { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return observation.subscriberCount == subscribers
    }

    @Test
    func `Every subscriber gets the initial hint, and a moved stamp hints only that directory`() async throws {
        let stamps = Stamps(), observation = RemoteDirectoryObservation(interval: 0.05)
        let a = Collector(), b = Collector(), other = Collector()
        let aTask = a.consume(observation.subscribe("a", stamp: stamps.stamp("a")))
        let bTask = b.consume(observation.subscribe("a", stamp: stamps.stamp("a")))
        let otherTask = other.consume(observation.subscribe("other", stamp: stamps.stamp("other")))
        try await a.wait(for: 1); try await b.wait(for: 1); try await other.wait(for: 1)
        #expect(observation.subscriberCount == 3 && observation.watchedDirectories.sorted() == ["a", "other"])
        stamps.set("a", "1")
        try await a.wait(for: 2); try await b.wait(for: 2)
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(other.count == 1 && a.count == 2)
        aTask.cancel(); bTask.cancel(); otherTask.cancel()
        #expect(await released(observation, to: 0) && observation.watchedDirectories.isEmpty)
    }

    @Test
    func `Cancelling one subscriber leaves the other polling`() async throws {
        let stamps = Stamps(), observation = RemoteDirectoryObservation(interval: 0.05)
        let a = Collector(), b = Collector()
        let aTask = a.consume(observation.subscribe("d", stamp: stamps.stamp("d")))
        let bTask = b.consume(observation.subscribe("d", stamp: stamps.stamp("d")))
        try await a.wait(for: 1); try await b.wait(for: 1)
        aTask.cancel()
        #expect(await released(observation, to: 1) && observation.watchedDirectories == ["d"])
        stamps.set("d", "1")
        try await b.wait(for: 2)
        bTask.cancel()
    }

    @Test
    func `An invalidation hints at once and restarts from a fresh baseline`() async throws {
        let stamps = Stamps(), observation = RemoteDirectoryObservation(interval: 0.05), a = Collector()
        let task = a.consume(observation.subscribe("d", stamp: stamps.stamp("d")))
        try await a.wait(for: 1)
        stamps.set("d", "1"); observation.invalidate(["d", "unwatched"])
        try await a.wait(for: 2)
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(a.count == 2)
        task.cancel()
    }

    @Test
    func `Paused observation polls nothing and hints everyone once on resume`() async throws {
        let stamps = Stamps(), observation = RemoteDirectoryObservation(interval: 0.05), a = Collector()
        let task = a.consume(observation.subscribe("d", stamp: stamps.stamp("d")))
        try await a.wait(for: 1)
        observation.setPaused(true)
        let readsAtPause = stamps.reads
        stamps.set("d", "1")
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(stamps.reads <= readsAtPause + 1 && a.count == 1)
        let late = Collector()
        let lateTask = late.consume(observation.subscribe("d", stamp: stamps.stamp("d")))
        try await late.wait(for: 1)
        observation.setPaused(false)
        try await a.wait(for: 2); try await late.wait(for: 2)
        task.cancel(); lateTask.cancel()
    }

    @Test
    func `A lost session ends every stream with its error`() async throws {
        struct Lost: Error {}
        let stamps = Stamps(), observation = RemoteDirectoryObservation(interval: 0.05)
        let a = Collector(), b = Collector()
        let aTask = a.consume(observation.subscribe("x", stamp: stamps.stamp("x")))
        let bTask = b.consume(observation.subscribe("y", stamp: stamps.stamp("y")))
        try await a.wait(for: 1); try await b.wait(for: 1)
        observation.finishAll(throwing: Lost())
        await aTask.value; await bTask.value
        #expect(a.ended is Lost && b.ended is Lost && observation.subscriberCount == 0 && observation.watchedDirectories.isEmpty)
    }
}
