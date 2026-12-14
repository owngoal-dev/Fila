import FilaLog
import FilaProtocol
import Foundation

struct FileSearchResult: Hashable {
    var directory: String
    var node: FileNode

    var path: String { directory == "/" ? "/" + node.name : directory + "/" + node.name }
}

enum FileSearch {
    static let resultLimit = 10000

    @MainActor
    @discardableResult
    static func run(
        root: String,
        needle: String,
        session: FileSession,
        limit: Int = resultLimit,
        onVisit: @MainActor (String) -> Void,
        onHit: @MainActor (FileSearchResult) -> Void,
    ) async -> Int {
        let needle = needle.lowercased()
        guard !needle.isEmpty, limit > 0 else { return 0 }
        FilaLog.info("search \"\(needle)\" under \(root)")
        let startedAt = Date()
        var frontier = [root]
        var next = 0
        var found = 0
        var skippedLinks = 0
        defer {
            FilaLog.info(
                "search \"\(needle)\" ended: \(found) hit(s), \(skippedLinks) link(s) not entered"
                    + (Task.isCancelled ? ", cancelled" : "")
                    + ", \(Int(Date().timeIntervalSince(startedAt) * 1000))ms",
            )
        }
        while next < frontier.count, found < limit {
            let directory = frontier[next]
            frontier[next] = ""
            next += 1
            guard !Task.isCancelled else { return skippedLinks }
            onVisit(directory)
            var seen: Set<String> = []
            do {
                for try await page in DirectoryReader.pages(in: directory, session: session) {
                    for node in page where seen.insert(node.name).inserted {
                        guard !Task.isCancelled else { return skippedLinks }
                        let hit = FileSearchResult(directory: directory, node: node)
                        if node.name.lowercased().contains(needle) {
                            onHit(hit)
                            found += 1
                            if found >= limit { return skippedLinks }
                        }
                        if node.kind == .directory {
                            frontier.append(hit.path)
                        } else if node.kind == .symbolicLink, node.link?.resolvedKind == .directory {
                            skippedLinks += 1
                        }
                    }
                }
            } catch {
                continue
            }
        }
        return skippedLinks
    }
}
