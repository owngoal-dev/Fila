import Darwin
import FilaBackendKit
@testable import FilaClient
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Cross-backend transfer")
@MainActor
struct FileTransferTests {
    let source = LocalScratch()
    let destination = LocalScratch()
    let stagingScratch = LocalScratch()

    private var staging: URL { URL(fileURLWithPath: stagingScratch.root, isDirectory: true) }

    private func adapter(_ scratch: LocalScratch) -> LocalFileServiceAdapter {
        LocalFileServiceAdapter(access: LocalFileService(), rootPath: scratch.root, observation: DirectoryObservation())
    }

    private func request(
        _ paths: [String], mode: TransferMode, policy: PublishPolicy = .failIfExists,
        source sourceService: (any FileService)? = nil,
        destination destinationService: (any WritableFileService)? = nil,
        into directory: String = "",
    ) throws -> TransferRequest {
        try TransferRequest(
            source: TransferSource(backend: BackendID("a"), service: sourceService ?? adapter(source), paths: paths.map(ServicePath.init)),
            destination: TransferDestination(backend: BackendID("b"), service: destinationService ?? adapter(destination), directory: ServicePath(directory)),
            mode: mode, policy: policy,
        )
    }

    private func run(_ request: TransferRequest, progress: CancelableLog<TransferProgressReport> = CancelableLog()) async -> TransferOutcome {
        await FileTransfer.run(request, staging: staging) { progress.append($0) }
    }

    private func contents(_ scratch: LocalScratch, _ relative: String) -> Data? { FileManager.default.contents(atPath: scratch.path(relative)) }

    private func names(_ scratch: LocalScratch, _ relative: String = "") -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: relative.isEmpty ? scratch.root : scratch.path(relative))) ?? [])
    }

    private func isDirectory(_ scratch: LocalScratch, _ relative: String) -> Bool {
        var status = stat()
        return lstat(scratch.path(relative), &status) == 0 && status.st_mode & S_IFMT == S_IFDIR
    }

    private func plantTree() -> Data {
        let big = Data((0 ..< (2 * LocalFileServiceAdapter.chunkSize + 11)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        source.directory("tree/sub"); source.directory("tree/empty")
        source.file("tree/a.txt", contents: "alpha")
        FileManager.default.createFile(atPath: source.path("tree/sub/big.bin"), contents: big)
        return big
    }

    private func expectTree(in scratch: LocalScratch, under prefix: String, big: Data) {
        #expect(contents(scratch, "\(prefix)/a.txt") == Data("alpha".utf8))
        #expect(contents(scratch, "\(prefix)/sub/big.bin") == big)
        #expect(isDirectory(scratch, "\(prefix)/empty") && names(scratch, "\(prefix)/empty").isEmpty)
    }

    @Test
    func `A file is copied, verified, and both ends say so`() async throws {
        source.file("one.txt", contents: "hello")
        let progress = CancelableLog<TransferProgressReport>()
        let outcome = try await run(request(["one.txt"], mode: .copy), progress: progress)
        #expect(outcome.succeeded && outcome.publishedFiles == 1)
        #expect(contents(destination, "one.txt") == Data("hello".utf8) && contents(source, "one.txt") == Data("hello".utf8))
        #expect(!names(destination).contains { $0.hasPrefix(".fila-transfer-") })
        #expect(Set(outcome.affected) == [FileLocation(backend: BackendID("b"), path: .root), FileLocation(backend: BackendID("a"), path: .root)])
        let last = try #require(progress.reports.last)
        #expect(last.bytesTotal == 5 && last.bytesDone == 5 && last.itemsDone == 1 && last.itemsTotal == 1 && !last.planning)
    }

    @Test
    func `A tree is copied with its hierarchy and its empty directories`() async throws {
        let big = plantTree()
        let outcome = try await run(request(["tree"], mode: .copy))
        #expect(outcome.succeeded && outcome.publishedFiles == 2)
        expectTree(in: destination, under: "tree", big: big)
        expectTree(in: source, under: "tree", big: big)
    }

    @Test
    func `A staged source counts each byte once and leaves the staging directory empty`() async throws {
        let big = plantTree()
        let progress = CancelableLog<TransferProgressReport>()
        let outcome = try await run(request(["tree"], mode: .copy, source: StagedService(inner: adapter(source))), progress: progress)
        #expect(outcome.succeeded)
        expectTree(in: destination, under: "tree", big: big)
        let last = try #require(progress.reports.last)
        #expect(last.bytesTotal == Int64(big.count + 5) && last.bytesDone == last.bytesTotal && names(stagingScratch).isEmpty)
    }

    @Test
    func `An occupied name is refused unless replacing, and replacing merges a directory`() async throws {
        source.file("one.txt", contents: "new"); destination.file("one.txt", contents: "old")
        #expect(try await run(request(["one.txt"], mode: .copy)).failure as? WriteFailure == .alreadyExists(ServicePath("one.txt")))
        #expect(contents(destination, "one.txt") == Data("old".utf8))
        #expect(try await run(request(["one.txt"], mode: .copy, policy: .replace)).succeeded)
        #expect(contents(destination, "one.txt") == Data("new".utf8))

        let big = plantTree()
        destination.directory("tree"); destination.file("tree/keep.txt", contents: "kept")
        #expect(try await run(request(["tree"], mode: .copy, policy: .replace)).succeeded)
        expectTree(in: destination, under: "tree", big: big)
        #expect(contents(destination, "tree/keep.txt") == Data("kept".utf8))
    }

    @Test
    func `Links are skipped and named, never dereferenced`() async throws {
        let big = plantTree()
        #expect(symlink(source.path("tree/a.txt"), source.path("tree/pointer")) == 0)
        let shortfall = try #require(try await run(request(["tree"], mode: .copy)).failure as? TransferShortfall)
        #expect(try shortfall.skipped == [ServicePath("tree/pointer")] && shortfall.retained.isEmpty)
        expectTree(in: destination, under: "tree", big: big)
        #expect(!names(destination, "tree").contains("pointer"))
    }

    @Test
    func `A chosen file name applies to the copy, and follows a link to its file`() async throws {
        source.file("a.txt", contents: "alpha")
        #expect(symlink(source.path("a.txt"), source.path("pointer")) == 0)
        for name in ["a.txt", "pointer"] {
            let outcome = try await run(TransferRequest(
                source: TransferSource(backend: BackendID("a"), service: StagedService(inner: adapter(source)), paths: [ServicePath(name)]),
                destination: TransferDestination(backend: BackendID("b"), service: adapter(destination), directory: .root),
                mode: .copy, policy: .failIfExists, fileName: "saved-" + name,
            ))
            #expect(outcome.failure == nil && contents(destination, "saved-" + name) == Data("alpha".utf8))
        }
        #expect(names(destination) == ["saved-a.txt", "saved-pointer"])
    }

    @Test
    func `Refusals are decided before the first byte`() async throws {
        let same = adapter(source)
        source.directory("dir"); source.file("dir/x.txt")
        #expect(try await run(request([], mode: .copy)).failure as? TransferRefusal == .nothingToTransfer)
        let conflict = try await run(TransferRequest(
            source: TransferSource(backend: BackendID("a"), service: same, paths: [ServicePath("dir"), ServicePath("dir")]),
            destination: TransferDestination(backend: BackendID("b"), service: adapter(destination), directory: .root),
            mode: .copy, policy: .failIfExists,
        ))
        #expect(conflict.failure as? TransferRefusal == .conflictingNames("dir"))
        let sameLocation = try await run(TransferRequest(
            source: TransferSource(backend: BackendID("a"), service: same, paths: [ServicePath("dir")]),
            destination: TransferDestination(backend: BackendID("a"), service: same, directory: .root),
            mode: .copy, policy: .failIfExists,
        ))
        #expect(try sameLocation.failure as? TransferRefusal == .sameLocation(ServicePath("dir")))
        let inside = try await run(TransferRequest(
            source: TransferSource(backend: BackendID("a"), service: same, paths: [ServicePath("dir")]),
            destination: TransferDestination(backend: BackendID("a"), service: same, directory: ServicePath("dir")),
            mode: .copy, policy: .failIfExists,
        ))
        #expect(try inside.failure as? TransferRefusal == .insideSource(ServicePath("dir")) && names(destination).isEmpty)
    }

    @Test
    func `A moved tree is complete at the destination and gone from the source`() async throws {
        let big = plantTree()
        source.file("beside.txt", contents: "stays")
        let outcome = try await run(request(["tree"], mode: .move))
        #expect(outcome.succeeded)
        expectTree(in: destination, under: "tree", big: big)
        #expect(names(source) == ["beside.txt"])
        #expect(try outcome.affected.contains(FileLocation(backend: BackendID("a"), path: ServicePath("tree/sub"))))
    }

    @Test
    func `A source that changed after it was read is copied but kept, and so is every directory above it`() async throws {
        let big = plantTree()
        let hooked = HookedService(inner: adapter(source)), touched = source.path("tree/a.txt")
        hooked.afterOpen = { path in
            guard path.name == "a.txt" else { return }
            var times = [timeval(tv_sec: 1_000_000, tv_usec: 0), timeval(tv_sec: 1_000_000, tv_usec: 0)]
            _ = utimes(touched, &times)
        }
        let shortfall = try #require(try await run(request(["tree"], mode: .move, source: hooked)).failure as? TransferShortfall)
        #expect(try shortfall.retained == [ServicePath("tree/a.txt"), ServicePath("tree")])
        expectTree(in: destination, under: "tree", big: big)
        #expect(contents(source, "tree/a.txt") == Data("alpha".utf8))
        #expect(!names(source, "tree").contains("sub") && !names(source, "tree").contains("empty"))
    }

    @Test
    func `A refused removal keeps the copy and reports the source as retained`() async throws {
        source.file("one.txt", contents: "hello")
        let hooked = HookedService(inner: adapter(source))
        hooked.refuseRemovals = true
        let shortfall = try #require(try await run(request(["one.txt"], mode: .move, source: hooked)).failure as? TransferShortfall)
        #expect(try shortfall.retained == [ServicePath("one.txt")])
        #expect(contents(destination, "one.txt") == Data("hello".utf8) && contents(source, "one.txt") == Data("hello".utf8))
    }

    @Test
    func `A move of links keeps the link and the directory it is in`() async throws {
        let big = plantTree()
        #expect(symlink(source.path("tree/a.txt"), source.path("tree/sub/pointer")) == 0)
        let shortfall = try #require(try await run(request(["tree"], mode: .move)).failure as? TransferShortfall)
        #expect(try shortfall.skipped == [ServicePath("tree/sub/pointer")] && shortfall.retained == [ServicePath("tree/sub"), ServicePath("tree")])
        expectTree(in: destination, under: "tree", big: big)
        #expect(names(source, "tree") == ["sub"] && names(source, "tree/sub") == ["pointer"])
    }

    @Test
    func `A move without a writable source is refused before anything is copied`() async throws {
        source.file("one.txt")
        let outcome = try await run(request(["one.txt"], mode: .move, source: ReadOnlyService(inner: adapter(source))))
        #expect(outcome.failure as? TransferRefusal == .sourceNotWritable && names(destination).isEmpty)
    }

    @Test
    func `A move within one backend is that backend's rename, root by root`() async throws {
        let big = plantTree()
        source.directory("target")
        let same = adapter(source)
        let outcome = try await run(TransferRequest(
            source: TransferSource(backend: BackendID("a"), service: same, paths: [ServicePath("tree")]),
            destination: TransferDestination(backend: BackendID("a"), service: same, directory: ServicePath("target")),
            mode: .move, policy: .failIfExists,
        ))
        #expect(outcome.succeeded)
        expectTree(in: source, under: "target/tree", big: big)
        #expect(!names(source).contains("tree") && names(stagingScratch).isEmpty)
    }

    @Test
    func `A lost publication reply stops the transfer with the name marked uncertain and keeps the source`() async throws {
        _ = plantTree()
        let flaky = FlakyDestination(inner: adapter(destination))
        flaky.loseReplyFor = try ServicePath("tree/a.txt")
        let shortfall = try #require(try await run(request(["tree"], mode: .move, destination: flaky)).failure as? TransferShortfall)
        #expect(try shortfall.uncertain == [ServicePath("tree/a.txt")] && shortfall.retained.isEmpty)
        #expect(contents(source, "tree/a.txt") == Data("alpha".utf8) && names(source, "tree/sub") == ["big.bin"])
    }

    @Test
    func `Cancellation keeps what was published, and leaves no temporary or staging file`() async throws {
        source.file("first.txt", contents: "first")
        FileManager.default.createFile(atPath: source.path("huge.bin"), contents: Data(count: 48 * LocalFileServiceAdapter.chunkSize))
        let progress = CancelableLog<TransferProgressReport>()
        let request = try request(["first.txt", "huge.bin"], mode: .move, source: StagedService(inner: adapter(source)))
        let task = Task {
            await FileTransfer.run(request, staging: staging) { report in
                progress.append(report)
                if report.bytesDone > 4 * Int64(LocalFileServiceAdapter.chunkSize) { progress.cancelOnce?() }
            }
        }
        progress.cancelOnce = { task.cancel() }
        let outcome = await task.value
        #expect(outcome.wasCancelled && contents(destination, "first.txt") == Data("first".utf8))
        #expect(!names(destination).contains("huge.bin") && !names(destination).contains { $0.hasPrefix(".fila-transfer-") })
        #expect(names(stagingScratch).isEmpty && contents(source, "first.txt") == Data("first".utf8) && names(source) == ["first.txt", "huge.bin"])
    }

    @Test
    func `A cancel during a move's cleanup is reported cancelled, never as a success with sources left behind`() async throws {
        source.file("one.txt", contents: "one"); source.file("two.txt", contents: "two")
        let hooked = HookedService(inner: adapter(source)), progress = CancelableLog<TransferProgressReport>()
        let request = try request(["one.txt", "two.txt"], mode: .move, source: hooked)
        let task = Task { await FileTransfer.run(request, staging: staging) { progress.append($0) } }
        hooked.beforeRemoval = { _ in progress.cancelOnce?() }
        progress.cancelOnce = { task.cancel() }
        let outcome = await task.value
        #expect(outcome.wasCancelled && !outcome.succeeded)
        #expect(contents(destination, "one.txt") == Data("one".utf8) && contents(destination, "two.txt") == Data("two".utf8))
        #expect(names(source) == ["two.txt"])
    }

    @Test
    func `Replacing into a link to a directory is refused rather than written through`() async throws {
        source.directory("tree"); source.file("tree/a.txt", contents: "alpha"); destination.directory("elsewhere")
        try FileManager.default.createSymbolicLink(atPath: destination.path("tree"), withDestinationPath: "elsewhere")
        let outcome = try await run(request(["tree"], mode: .copy, policy: .replace))
        guard case let WriteFailure.alreadyExists(path)? = outcome.failure else {
            Issue.record("expected alreadyExists, got \(String(describing: outcome.failure))")
            return
        }
        #expect(try path == ServicePath("tree") && names(destination, "elsewhere").isEmpty)
    }

    @Test
    func `A source that grew before it was read is copied whole, and a move keeps it`() async throws {
        source.file("log.txt", contents: "line one\n")
        let hooked = HookedService(inner: adapter(source)), appended = source.path("log.txt")
        hooked.afterOpen = { path in
            guard path.name == "log.txt" else { return }
            let handle = FileHandle(forWritingAtPath: appended)
            handle?.seekToEndOfFile()
            handle?.write(Data("line two\n".utf8))
            try? handle?.close()
        }
        #expect(try await run(request(["log.txt"], mode: .copy, source: hooked)).succeeded)
        #expect(contents(destination, "log.txt") == Data("line one\nline two\n".utf8))

        let shortfall = try #require(try await run(request(["log.txt"], mode: .move, policy: .replace, source: hooked)).failure as? TransferShortfall)
        #expect(try shortfall.retained == [ServicePath("log.txt")])
        #expect(contents(source, "log.txt") == Data("line one\nline two\nline two\n".utf8))
    }
}

private protocol ForwardingFileService: FileService {
    var inner: LocalFileServiceAdapter { get }
}

private extension ForwardingFileService {
    func list(_ directory: ServicePath) async throws -> FileListing { try await inner.list(directory) }
    func details(_ path: ServicePath) async throws -> FileEntry { try await inner.details(path) }
    func copyContents(of path: ServicePath, to descriptor: Int32, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await inner.copyContents(of: path, to: descriptor, progress: progress)
    }
    func changes(in directory: ServicePath) async throws -> AsyncThrowingStream<Void, Error> { try await inner.changes(in: directory) }
}

private protocol ForwardingWritableFileService: ForwardingFileService, WritableFileService {}

private extension ForwardingWritableFileService {
    func createDirectory(_ directory: ServicePath) async throws { try await inner.createDirectory(directory) }
    func writeFile(from descriptor: Int32, size: Int64, to destination: ServicePath, policy: PublishPolicy, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await inner.writeFile(from: descriptor, size: size, to: destination, policy: policy, progress: progress)
    }
    func removeFile(_ path: ServicePath) async throws { try await inner.removeFile(path) }
    func removeEmptyDirectory(_ path: ServicePath) async throws { try await inner.removeEmptyDirectory(path) }
    func move(_ source: ServicePath, to destination: ServicePath, policy: PublishPolicy) async throws {
        try await inner.move(source, to: destination, policy: policy)
    }
}

private final class HookedService: ForwardingWritableFileService, DescriptorFileService, @unchecked Sendable {
    let inner: LocalFileServiceAdapter
    var afterOpen: (@Sendable (ServicePath) -> Void)?
    var beforeRemoval: (@Sendable (ServicePath) -> Void)?
    var refuseRemovals = false
    struct Refused: Error {}
    init(inner: LocalFileServiceAdapter) { self.inner = inner }

    func openForReading(_ path: ServicePath) async throws -> Int32 {
        let descriptor = try await inner.openForReading(path)
        afterOpen?(path)
        return descriptor
    }

    func removeFile(_ path: ServicePath) async throws {
        if refuseRemovals { throw Refused() }
        beforeRemoval?(path)
        try await inner.removeFile(path)
    }

    func removeEmptyDirectory(_ path: ServicePath) async throws {
        if refuseRemovals { throw Refused() }
        try await inner.removeEmptyDirectory(path)
    }
}

private final class StagedService: ForwardingWritableFileService, @unchecked Sendable {
    let inner: LocalFileServiceAdapter
    init(inner: LocalFileServiceAdapter) { self.inner = inner }
}

private final class ReadOnlyService: ForwardingFileService, @unchecked Sendable {
    let inner: LocalFileServiceAdapter
    init(inner: LocalFileServiceAdapter) { self.inner = inner }
}

private final class FlakyDestination: ForwardingWritableFileService, @unchecked Sendable {
    let inner: LocalFileServiceAdapter
    var loseReplyFor: ServicePath?
    init(inner: LocalFileServiceAdapter) { self.inner = inner }

    func writeFile(from descriptor: Int32, size: Int64, to destination: ServicePath, policy: PublishPolicy, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await inner.writeFile(from: descriptor, size: size, to: destination, policy: policy, progress: progress)
        if destination == loseReplyFor { throw WriteFailure.publicationUnknown(destination) }
    }
}
