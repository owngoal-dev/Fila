import FilaProtocol
import Foundation

enum FolderSize {
    struct Totals: Equatable {
        var size: Int64 = 0
        var allocatedSize: Int64 = 0
        var items = 0
        var unreadableFolders = 0
    }

    @MainActor
    static func count(
        _ root: String,
        session: FileSession,
        interval: TimeInterval = 0.25,
        onProgress: @MainActor (Totals) -> Void,
    ) async -> Totals? {
        var totals = Totals()
        var frontier = [root]
        var volumes = [""]
        var next = 0
        var linkedFiles: Set<LinkedFile> = []
        let mountList = (try? await session.perform(retryOnDisconnect: true) { try await $0.mountPoints() }) ?? []
        let mounts = Set(mountList.map { volumeKey($0.path) })
        var reportedAt = Date()
        while next < frontier.count {
            let directory = frontier[next]
            let volume = volumes[next]
            frontier[next] = ""
            next += 1
            var seen: Set<String> = []
            do {
                for try await page in DirectoryReader.pages(in: directory, session: session) {
                    for node in page where seen.insert(node.name).inserted {
                        totals.items += 1
                        if node.kind == .directory {
                            totals.allocatedSize += node.allocatedSize
                            let child = directory == "/" ? "/" + node.name : directory + "/" + node.name
                            frontier.append(child)
                            volumes.append(mounts.contains(volumeKey(child)) ? child : volume)
                            continue
                        }
                        if node.linkCount > 1, !linkedFiles.insert(LinkedFile(volume: volume, inode: node.inode)).inserted {
                            continue
                        }
                        totals.size += node.size
                        totals.allocatedSize += node.allocatedSize
                    }
                    if Date().timeIntervalSince(reportedAt) >= interval {
                        reportedAt = Date()
                        onProgress(totals)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return nil }
                totals.unreadableFolders += 1
            }
            guard !Task.isCancelled else { return nil }
        }
        return totals
    }

    private struct LinkedFile: Hashable {
        var volume: String
        var inode: UInt64
    }

    private static func volumeKey(_ path: String) -> String {
        path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
    }
}
