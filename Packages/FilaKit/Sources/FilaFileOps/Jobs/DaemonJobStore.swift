import Darwin
import FilaProtocol
import Foundation

/// Persists completed persistent-job outcomes so `filad` can idle-exit after finishing
/// detached work and still report the outcome when Fila reconnects later.
public final class DaemonJobStore: @unchecked Sendable {
    public static let defaultLimit = 20

    private let url: URL
    private let limit: Int
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(url: URL = DaemonJobStore.defaultURL, limit: Int = DaemonJobStore.defaultLimit) {
        self.url = url
        self.limit = max(1, limit)
    }

    public static var defaultURL: URL {
        FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("wiki.qaq.filad-jobs.json", isDirectory: false)
    }

    public func load() -> [JobSnapshot] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode([JobSnapshot].self, from: data)
        else { return [] }
        return Array(decoded.suffix(limit))
    }

    public func record(_ snapshot: JobSnapshot) {
        var entries = load()
        entries.removeAll { $0.taskID == snapshot.taskID }
        entries.append(snapshot)
        if entries.count > limit {
            entries.removeFirst(entries.count - limit)
        }
        save(entries)
    }

    private func save(_ entries: [JobSnapshot]) {
        guard let data = try? encoder.encode(entries) else { return }
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".wiki.qaq.filad-jobs-\(UUID().uuidString)", isDirectory: false)
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return }
        let wrote: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let count = write(descriptor, base.advanced(by: offset), raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += count
            }
            return true
        }
        _ = fsync(descriptor)
        close(descriptor)
        guard wrote, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            return
        }
    }
}
