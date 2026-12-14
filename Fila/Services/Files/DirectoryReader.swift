import FilaClient
import FilaLog
import FilaProtocol
import Foundation

enum DirectoryReader {
    static let maximumEntryCount = 50000

    @MainActor
    static func pages(in path: String, session: FileSession) -> Pages {
        Pages(path: path, session: session, link: session.link)
    }

    struct Pages: AsyncSequence {
        typealias Element = [FileNode]
        let path: String
        let session: FileSession
        let link: any LocalFileAccess

        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(path: path, session: session, link: link) }

        final class AsyncIterator: AsyncIteratorProtocol {
            let path: String
            let session: FileSession
            let link: any LocalFileAccess
            private var cursor: UInt64? = 0

            init(path: String, session: FileSession, link: any LocalFileAccess) {
                self.path = path
                self.session = session
                self.link = link
            }

            deinit {
                guard let cursor, cursor != 0 else { return }
                let link = link
                Task { try? await link.closeDirectory(cursor: cursor) }
            }

            func next() async throws -> [FileNode]? {
                try Task.checkCancellation()
                guard let cursor else { return nil }
                let path = path
                let page = try await session.perform(retryOnDisconnect: true) {
                    try Task.checkCancellation()
                    return try await $0.list(directory: path, cursor: cursor)
                }
                self.cursor = page.cursor == 0 ? nil : page.cursor
                try Task.checkCancellation()
                return page.entries
            }
        }
    }

    @MainActor
    static func stream(in directory: String, session: FileSession) -> AsyncThrowingStream<[FileNode], Error> {
        guard session.hello?.isPrivileged == true else {
            let pages = pages(in: directory, session: session).makeAsyncIterator()
            return AsyncThrowingStream { try await pages.next() }
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var delivered = false
                do {
                    let descriptor = try await session.perform(retryOnDisconnect: true) {
                        try await $0.open(directory, flags: O_RDONLY | O_DIRECTORY)
                    }
                    let entries = DirectoryBulkReader.entries(in: DirectoryDescriptor(descriptor: descriptor), path: directory, limit: maximumEntryCount) { name in
                        let path = (directory as NSString).appendingPathComponent(name)
                        let details = try? await session.perform { try await $0.details(of: path) }
                        return details?.node.link?.resolvedKind
                    }
                    for try await batch in entries {
                        delivered = true
                        continuation.yield(batch)
                    }
                    continuation.finish()
                } catch {
                    // Fall back to daemon-paged listing if bulk-read failed before delivering any batch.
                    guard !delivered, !(error is CancellationError), !Task.isCancelled else {
                        continuation.finish(throwing: error)
                        return
                    }
                    let described = (error as? FilaFailure).map(FilaLog.describe) ?? String(describing: error)
                    FilaLog.verbose("list \(directory): \(described) reading here, listing through the daemon")
                    do {
                        for try await page in pages(in: directory, session: session) {
                            continuation.yield(page)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func entries(in path: String, session: FileSession, limit: Int = maximumEntryCount) async throws -> [FileNode] {
        var entries: [FileNode] = []
        for try await page in await pages(in: path, session: session) {
            guard page.count <= limit - entries.count else { throw FilaFailure(errno: E2BIG, path: path) }
            entries.append(contentsOf: page)
        }
        return entries
    }
}
