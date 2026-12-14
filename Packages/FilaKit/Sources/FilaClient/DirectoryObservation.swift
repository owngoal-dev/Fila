import FilaBackendKit
import FilaLog
import Foundation

@MainActor
final class DirectoryObservation {
    nonisolated static let pollInterval: TimeInterval = 5

    private struct Subscriber {
        let directory: String
        let continuation: AsyncThrowingStream<Void, Error>.Continuation
    }

    private struct WatchState {
        var task: Task<Void, Never>
        var count: Int
        let stat: @Sendable () async throws -> Double
        var baseline: Double?
        var baselinePending = false
    }

    private var subscribers: [UUID: Subscriber] = [:]
    private var states: [String: WatchState] = [:]
    private var paused = false
    private let interval: TimeInterval

    init(interval: TimeInterval = DirectoryObservation.pollInterval) {
        self.interval = interval
    }

    func subscribe(_ directory: String, stat: @escaping @Sendable () async throws -> Double) -> AsyncThrowingStream<Void, Error> {
        let token = UUID()
        let (stream, continuation) = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[token] = Subscriber(directory: directory, continuation: continuation)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.remove(token) }
        }
        if let state = states[directory] {
            states[directory]?.count += 1
            if paused || !state.baselinePending { continuation.yield(()) }
        } else if paused {
            states[directory] = WatchState(task: Task {}, count: 1, stat: stat)
            continuation.yield(())
        } else {
            states[directory] = WatchState(task: Task {}, count: 1, stat: stat)
            let task = watch(directory)
            states[directory]?.task = task
        }
        return stream
    }

    func invalidate(_ absolutePaths: [String]) {
        let changed = absolutePaths.map(Self.canonical)
        var affected: Set<String> = []
        for subscriber in subscribers.values {
            let current = Self.canonical(subscriber.directory)
            if changed.contains(where: { current == $0 || current.hasPrefix($0 == "/" ? "/" : $0 + "/") }) {
                affected.insert(subscriber.directory)
            }
        }
        for directory in affected {
            if paused {
                hint(directory)
            } else {
                states[directory]?.task.cancel()
                let task = watch(directory)
                states[directory]?.task = task
            }
        }
    }

    func setPaused(_ paused: Bool) {
        guard self.paused != paused else { return }
        self.paused = paused
        if paused {
            for state in states.values { state.task.cancel() }
        } else {
            for directory in states.keys {
                let task = watch(directory)
                states[directory]?.task = task
            }
        }
    }

    var subscriberCount: Int { subscribers.count }
    var watchedDirectories: [String] { Array(states.keys) }

    private func remove(_ token: UUID) {
        guard let subscriber = subscribers.removeValue(forKey: token),
              var state = states[subscriber.directory] else { return }
        state.count -= 1
        if state.count == 0 {
            state.task.cancel()
            states[subscriber.directory] = nil
        } else {
            states[subscriber.directory] = state
        }
    }

    private func watch(_ directory: String) -> Task<Void, Never> {
        let interval = interval
        states[directory]?.baselinePending = true
        return Task { [weak self] in
            guard await self?.rebaseline(directory) == true else { return }
            self?.states[directory]?.baselinePending = false
            self?.hint(directory)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await tick(directory)
            }
        }
    }

    private func rebaseline(_ directory: String) async -> Bool {
        guard let stat = states[directory]?.stat else { return false }
        let now = try? await stat()
        guard !Task.isCancelled else { return false }
        states[directory]?.baseline = now
        return true
    }

    private func tick(_ directory: String) async {
        guard let stat = states[directory]?.stat,
              let now = try? await stat(),
              !Task.isCancelled else { return }
        let previous = states[directory]?.baseline
        states[directory]?.baseline = now
        guard let previous, previous != now else { return }
        hint(directory)
    }

    private func hint(_ directory: String) {
        for subscriber in subscribers.values where subscriber.directory == directory {
            subscriber.continuation.yield(())
        }
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}
