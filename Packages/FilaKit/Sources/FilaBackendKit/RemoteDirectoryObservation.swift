import Foundation

@MainActor
public final class RemoteDirectoryObservation {
    public nonisolated static let pollInterval: TimeInterval = 5
    public typealias Stamp = @Sendable () async throws -> String

    private struct Subscriber {
        let directory: String
        let continuation: AsyncThrowingStream<Void, Error>.Continuation
    }

    private struct Watch {
        var task: Task<Void, Never>
        var count: Int
        let stamp: Stamp
        var baseline: String?
        var baselinePending = false
    }

    private var subscribers: [UUID: Subscriber] = [:]
    private var watches: [String: Watch] = [:]
    private var paused = false
    private let interval: TimeInterval

    public nonisolated init(interval: TimeInterval = RemoteDirectoryObservation.pollInterval) {
        self.interval = interval
    }

    public func subscribe(_ directory: String, stamp: @escaping Stamp) -> AsyncThrowingStream<Void, Error> {
        let token = UUID()
        let (stream, continuation) = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[token] = Subscriber(directory: directory, continuation: continuation)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.remove(token) }
        }
        if let watch = watches[directory] {
            watches[directory]?.count += 1
            if paused || !watch.baselinePending { continuation.yield(()) }
        } else {
            watches[directory] = Watch(task: Task {}, count: 1, stamp: stamp)
            if paused {
                continuation.yield(())
            } else {
                // Separate statement avoids overlapping write access on `watches`.
                let task = watch(directory)
                watches[directory]?.task = task
            }
        }
        return stream
    }

    public func invalidate(_ directories: [String]) {
        for directory in Set(directories) where watches[directory] != nil {
            if paused {
                hint(directory)
            } else {
                watches[directory]?.task.cancel()
                let task = watch(directory)
                watches[directory]?.task = task
            }
        }
    }

    public func finishAll(throwing error: Error) {
        let ending = subscribers
        subscribers = [:]
        for watch in watches.values { watch.task.cancel() }
        watches = [:]
        for subscriber in ending.values { subscriber.continuation.finish(throwing: error) }
    }

    public func setPaused(_ paused: Bool) {
        guard self.paused != paused else { return }
        self.paused = paused
        if paused {
            for watch in watches.values { watch.task.cancel() }
        } else {
            for directory in watches.keys {
                let task = watch(directory)
                watches[directory]?.task = task
            }
        }
    }

    public var subscriberCount: Int { subscribers.count }
    public var watchedDirectories: [String] { Array(watches.keys) }

    private func remove(_ token: UUID) {
        guard let subscriber = subscribers.removeValue(forKey: token),
              var watch = watches[subscriber.directory]
        else { return }
        watch.count -= 1
        if watch.count <= 0 {
            watch.task.cancel()
            watches[subscriber.directory] = nil
        } else {
            watches[subscriber.directory] = watch
        }
    }

    private func watch(_ directory: String) -> Task<Void, Never> {
        let interval = interval
        watches[directory]?.baselinePending = true
        return Task { [weak self] in
            guard await self?.rebaseline(directory) == true else { return }
            self?.watches[directory]?.baselinePending = false
            self?.hint(directory)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await tick(directory)
            }
        }
    }

    private func rebaseline(_ directory: String) async -> Bool {
        guard let stamp = watches[directory]?.stamp else { return false }
        let now = try? await stamp()
        guard !Task.isCancelled else { return false }
        watches[directory]?.baseline = now
        return true
    }

    private func tick(_ directory: String) async {
        guard let stamp = watches[directory]?.stamp,
              let now = try? await stamp(), !Task.isCancelled
        else { return }
        let previous = watches[directory]?.baseline
        watches[directory]?.baseline = now
        guard let previous, previous != now else { return }
        hint(directory)
    }

    private func hint(_ directory: String) {
        for subscriber in subscribers.values where subscriber.directory == directory {
            subscriber.continuation.yield(())
        }
    }
}
