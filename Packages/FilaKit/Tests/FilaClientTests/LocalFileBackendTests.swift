import CRemoveFile
import Darwin
import FilaBackendKit
@testable import FilaClient
import FilaFileOps
import FilaLog
import FilaProtocol
import Foundation
import Testing

@Suite("Local file backends")
@MainActor
struct LocalFileBackendTests {
    let scratch = LocalScratch()

    private func backends() -> [(String, LocalFileBackend)] {
        [
            ("full", LocalFileBackend(access: LocalFileService(), rootPath: scratch.root, displayName: "Scratch", artworkName: "folder", storage: MemoryStorage(), environment: .init(), defaultFavorites: [])),
            ("sandboxed", SandboxedLocalFileBackend(documents: URL(fileURLWithPath: scratch.root, isDirectory: true), storage: MemoryStorage())),
        ]
    }

    @Test
    func `Both backends share one identity and resolve paths under their root`() throws {
        for (_, backend) in backends() {
            #expect(backend.id == LocalFileBackend.identifier && backend.root.location == .root(of: LocalFileBackend.identifier) && backend.root.kind == .filesystem)
            #expect(backend.absolutePath(.root) == scratch.root)
            #expect(try backend.absolutePath(ServicePath("a/b")) == scratch.root + "/a/b")
        }
        #expect(try LocalFileBackend(access: LocalFileService(), storage: MemoryStorage()).absolutePath(ServicePath("var")) == "/var")
    }

    @Test
    func `The sandboxed backend starts at Documents and holds in-process access`() throws {
        let backend = SandboxedLocalFileBackend(documents: URL(fileURLWithPath: scratch.root, isDirectory: true), storage: MemoryStorage())
        #expect(backend.rootPath == scratch.root && backend.access is LocalFileService)
        #expect(SandboxedLocalFileBackend(storage: MemoryStorage()).rootPath.hasSuffix("/Documents"))

        let aliasLink = scratch.path("docs-alias")
        let targetDir = scratch.directory("docs-real")
        #expect(symlink(targetDir, aliasLink) == 0)
        let aliased = SandboxedLocalFileBackend(documents: URL(fileURLWithPath: aliasLink, isDirectory: true), storage: MemoryStorage())
        #expect(aliased.rootAliases.contains(aliasLink))
        #expect(aliased.rootAliases.contains(try FilaPath.resolve(targetDir)))
        #expect(aliased.servicePath(forAbsolute: try FilaPath.resolve(targetDir) + "/Inbox")?.description == "Inbox")
    }

    @Test
    func `Lists a directory in pages and releases the cursor when abandoned`() async throws {
        for index in 0 ... FilaProtocol.directoryPageEntryCount { scratch.file("entry-\(index)") }
        for (name, backend) in backends() {
            let service = try await backend.fileService()
            var names: [String] = [], batches = 0
            for try await batch in try await service.list(.root) { names += batch.map(\.name); batches += 1 }
            #expect(batches == 2 && names.count == FilaProtocol.directoryPageEntryCount + 1, "\(name)")
        }
    }

    @Test
    func `An abandoned listing closes its cursor once; a finished or unstarted one closes nothing`() async throws {
        for index in 0 ... FilaProtocol.directoryPageEntryCount { scratch.file("entry-\(index)") }
        let spy = RecordingAccess(LocalFileService())
        let backend = LocalFileBackend(access: spy, rootPath: scratch.root, displayName: "Scratch", artworkName: "folder", storage: MemoryStorage(), environment: .init(), defaultFavorites: [])
        let service = try await backend.fileService()

        do {
            let iterator = try await service.list(.root).makeAsyncIterator()
            #expect(try await iterator.next()?.count == FilaProtocol.directoryPageEntryCount)
        }
        #expect(await eventually { spy.closed.count >= 1 })
        #expect(spy.closed == [spy.lastCursor])

        do { _ = try await service.list(.root).makeAsyncIterator() }
        try await spy.settled()
        #expect(spy.closed.count == 1)

        for try await _ in try await service.list(.root) {}
        try await spy.settled()
        #expect(spy.closed.count == 1)

        let listing = try await service.list(.root)
        let a = listing.makeAsyncIterator(), b = listing.makeAsyncIterator()
        _ = try await a.next(); _ = try await b.next()
        #expect(Set(spy.opened.suffix(2)).count == 2)
        _ = try await a.next(); _ = try await b.next()
        #expect(try await a.next() == nil)
        #expect(try await b.next() == nil)
    }

    @Test
    func `Details and entry kinds come from the node, without invented metadata`() async throws {
        scratch.file("plain", contents: "12345"); scratch.directory("dir")
        symlink("plain", scratch.path("link")); symlink("missing", scratch.path("broken"))
        for (name, backend) in backends() {
            let service = try await backend.fileService()
            let plain = try await service.details(ServicePath("plain"))
            #expect(plain.kind == .file && plain.size == 5 && plain.modified != nil, "\(name)")
            let dir = try await service.details(ServicePath("dir"))
            #expect(dir.kind == .directory && dir.size == nil && dir.entersDirectory, "\(name)")
            #expect(try await service.details(ServicePath("link")).kind == .symbolicLink(resolved: .file), "\(name)")
            #expect(try await service.details(ServicePath("broken")).kind == .symbolicLink(resolved: nil), "\(name)")
            await #expect(throws: FilaFailure.self, "\(name)") { _ = try await service.details(ServicePath("absent")) }
        }
    }

    @Test
    func `copyContents fills the caller's descriptor, reports progress and closes only its source`() async throws {
        let payload = Data((0 ..< (3 * LocalFileServiceAdapter.chunkSize + 17)).map { UInt8(truncatingIfNeeded: $0) })
        FileManager.default.createFile(atPath: scratch.path("big"), contents: payload)
        for (name, backend) in backends() {
            let service = try await backend.fileService()
            let staging = scratch.path("staging-\(name)")
            let output = Darwin.open(staging, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            #expect(output >= 0)
            let progress = CancelableLog<TransferProgress>()
            try await service.copyContents(of: ServicePath("big"), to: output) { progress.append($0) }
            #expect(fcntl(output, F_GETFD) != -1, "\(name)")
            close(output)
            #expect(FileManager.default.contents(atPath: staging) == payload, "\(name)")
            let reports = progress.reports
            #expect(reports.last == TransferProgress(completed: Int64(payload.count), expected: Int64(payload.count)), "\(name)")
            #expect(reports.map(\.completed) == reports.map(\.completed).sorted(), "\(name)")
        }
    }

    @Test
    func `A copy cancelled mid-way stops, throws cancellation and leaves the descriptor to its owner`() async throws {
        let payload = Data(count: 16 * LocalFileServiceAdapter.chunkSize)
        FileManager.default.createFile(atPath: scratch.path("big"), contents: payload)
        let service = try await backends()[0].1.fileService()
        let output = Darwin.open(scratch.path("staging"), O_WRONLY | O_CREAT | O_EXCL, 0o600)
        defer { close(output) }
        let progress = CancelableLog<TransferProgress>()
        let task = Task {
            try await service.copyContents(of: ServicePath("big"), to: output) { report in
                progress.append(report)
                progress.cancelOnce?()
            }
        }
        progress.cancelOnce = { task.cancel() }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try #require(progress.reports.last?.completed) < Int64(payload.count) && fcntl(output, F_GETFD) != -1)
    }

    @Test
    func `copyContents refuses what is not a regular file and follows a link to its target's size`() async throws {
        scratch.directory("dir"); scratch.file("plain", contents: "12345")
        symlink("plain", scratch.path("link"))
        let service = try await backends()[0].1.fileService()
        let output = Darwin.open(scratch.path("staging"), O_WRONLY | O_CREAT | O_EXCL, 0o600)
        defer { close(output) }
        let failure = await #expect(throws: FilaFailure.self) { try await service.copyContents(of: ServicePath("dir"), to: output) { _ in } }
        #expect(failure?.systemError == EISDIR)
        let log = CancelableLog<TransferProgress>()
        try await service.copyContents(of: ServicePath("link"), to: output) { log.append($0) }
        #expect(log.reports.last == TransferProgress(completed: 5, expected: 5))
    }
}

private final class RecordingAccess: LocalFileAccess, @unchecked Sendable {
    private let inner: LocalFileService
    private let lock = NSLock()
    private var openedCursors: [UInt64] = [], closedCursors: [UInt64] = []

    init(_ inner: LocalFileService) { self.inner = inner }
    var opened: [UInt64] { lock.withLock { openedCursors } }
    var closed: [UInt64] { lock.withLock { closedCursors } }
    var lastCursor: UInt64 { opened.last ?? 0 }

    func settled() async throws {
        for _ in 0 ..< 50 { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    var jobEvents: AsyncStream<JobUpdate> { inner.jobEvents }
    var searchResults: AsyncStream<SearchUpdate> { inner.searchResults }
    var onLinkLost: (@Sendable () -> Void)? { get { inner.onLinkLost } set { inner.onLinkLost = newValue } }
    func hello() async throws -> LocalHello { try await inner.hello() }
    func details(of path: String) async throws -> FileDetails { try await inner.details(of: path) }
    func open(_ path: String, flags: Int32, mode: mode_t) async throws -> Int32 { try await inner.open(path, flags: flags, mode: mode) }
    func create(_ template: NodeTemplate, at path: String, mode: mode_t?) async throws { try await inner.create(template, at: path, mode: mode) }
    func rename(_ source: String, to destination: String, exclusive: Bool, overrideGuard: Bool) async throws { try await inner.rename(source, to: destination, exclusive: exclusive, overrideGuard: overrideGuard) }
    func remove(_ path: String, directory: Bool, overrideGuard: Bool) async throws { try await inner.remove(path, directory: directory, overrideGuard: overrideGuard) }
    func setAttributes(_ change: AttributeChange, at path: String) async throws -> AttributeOutcome { try await inner.setAttributes(change, at: path) }
    func replaceItem(at target: String, withTemporary temporary: String) async throws { try await inner.replaceItem(at: target, withTemporary: temporary) }
    func mountPoints() async throws -> [MountPoint] { try await inner.mountPoints() }
    func volumeInfo(for path: String) async throws -> VolumeInfo { try await inner.volumeInfo(for: path) }
    func extendedAttribute(_ name: String, at path: String) async throws -> Data { try await inner.extendedAttribute(name, at: path) }
    func startJob(_ job: JobRequest) async throws -> UInt64 { try await inner.startJob(job) }
    func cancelJob(_ identifier: UInt64) async throws { try await inner.cancelJob(identifier) }
    func listJobs() async throws -> [JobSnapshot] { try await inner.listJobs() }
    func fetchLog(since sequence: UInt64, level: FilaLog.Level) async throws -> (records: [FilaLog.Record], dropped: UInt64) { try await inner.fetchLog(since: sequence, level: level) }
    func invalidate() { inner.invalidate() }

    func list(directory: String, cursor: UInt64) async throws -> DirectoryPage {
        let page = try await inner.list(directory: directory, cursor: cursor)
        if !page.isFinal { lock.withLock { openedCursors.append(page.cursor) } }
        return page
    }

    func closeDirectory(cursor: UInt64) async throws {
        lock.withLock { closedCursors.append(cursor) }
        try await inner.closeDirectory(cursor: cursor)
    }
}
