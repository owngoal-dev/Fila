import CRemoveFile
import Darwin
@testable import FilaClient
@testable import FilaProtocol
import Foundation
import Testing

@Suite("In-process backend")
struct LocalFileServiceTests {
    let scratch = LocalScratch()

    private func link() -> any LocalFileAccess { LocalFileService() }

    @Test
    func `A container it cannot read out of reads as sandboxed`() {
        guard geteuid() != 0 else { return }
        let container = scratch.directory("Application/UUID")
        #expect(LocalFileService.probeReach(container: container) == .user)
        chmod(scratch.path("Application"), 0)
        defer { chmod(scratch.path("Application"), 0o755) }
        #expect(LocalFileService.probeReach(container: container) == .container)
    }

    @Test
    func `Lists a directory`() async throws {
        scratch.file("one"); scratch.file("two")
        let page = try await link().list(directory: scratch.root)
        #expect(Set(page.entries.map(\.name)) == ["one", "two"] && page.isFinal)
    }

    @Test
    func `The client releases an abandoned listing through its selected backend`() async throws {
        for index in 0 ... FilaProtocol.directoryPageEntryCount { scratch.file("entry-\(index)") }
        let link = link()
        let page = try await link.list(directory: scratch.root)
        #expect(!page.isFinal)
        try await link.closeDirectory(cursor: page.cursor)
        let failure = await #expect(throws: FilaFailure.self) { _ = try await link.list(directory: scratch.root, cursor: page.cursor) }
        #expect(failure?.systemError == ESTALE)
        let replacement = try await link.list(directory: scratch.root)
        #expect(replacement.entries.count == FilaProtocol.directoryPageEntryCount)
        try await link.closeDirectory(cursor: replacement.cursor)
    }

    @Test
    func `Creates, stats and opens a file`() async throws {
        let link = link()
        try await link.create(.emptyFile, at: scratch.path("new.txt"))
        let details = try await link.details(of: scratch.path("new.txt"))
        #expect(details.path == scratch.path("new.txt") && !details.isDestructionProtected)
        let descriptor = try await link.open(scratch.path("new.txt"), flags: O_WRONLY)
        #expect(descriptor >= 0 && write(descriptor, "fila", 4) == 4)
        close(descriptor)
        #expect(try await link.details(of: scratch.path("new.txt")).node.size == 4)
    }

    @Test
    func `Renames, and reports the volume it renamed on`() async throws {
        let link = link()
        scratch.file("before")
        try await link.rename(scratch.path("before"), to: scratch.path("after"), exclusive: true)
        #expect(!exists(scratch.path("before")) && exists(scratch.path("after")))
        #expect(try await !link.volumeInfo(for: scratch.root).mountPoint.isEmpty)
    }

    @Test
    func `A copy job runs and reports its completion on the stream`() async throws {
        let link = link()
        scratch.directory("tree/inner"); scratch.file("tree/inner/leaf", contents: "bytes")
        let identifier = try await link.startJob(JobRequest(kind: .copy, sources: [scratch.path("tree")], destination: scratch.directory("landing")))
        var outcome: FilaFailure?
        for await update in link.jobEvents where update.identifier == identifier {
            if case let .completed(failure, _) = update.event { outcome = failure; break }
        }
        #expect(outcome?.code == .success && exists(scratch.path("landing/tree/inner/leaf")))
    }

    @Test
    func `FilaGuard refuses a protected node here exactly as in the daemon`() async throws {
        let link = link()
        await #expect(throws: FilaFailure(code: .protectedPath, path: "/usr")) {
            try await link.rename("/usr", to: scratch.path("usr"))
        }
    }

    @Test
    func `A protected node is reported as protected so the app can grey it out`() async throws {
        #expect(try await link().details(of: "/usr").isDestructionProtected)
    }
}

final class LocalScratch {
    let root: String

    init() {
        let created = "/private/tmp/fila-client-tests-\(getpid())-\(UInt32.random(in: 0 ..< .max))"
        precondition(mkdir(created, 0o755) == 0, "scratch: \(String(cString: strerror(errno)))")
        root = created
    }

    deinit { removefile(root, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) }

    func path(_ relative: String) -> String { root + "/" + relative }

    @discardableResult
    func directory(_ relative: String) -> String {
        var built = root
        for component in relative.split(separator: "/") {
            built += "/" + component
            precondition(mkdir(built, 0o755) == 0 || errno == EEXIST, "mkdir \(built)")
        }
        return built
    }

    @discardableResult
    func file(_ relative: String, contents: String = "fila") -> String {
        let path = path(relative)
        let descriptor = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0o644)
        precondition(descriptor >= 0, "open \(path)")
        contents.withCString { _ = write(descriptor, $0, strlen($0)) }
        close(descriptor)
        return path
    }
}

func exists(_ path: String) -> Bool {
    var found = stat()
    return lstat(path, &found) == 0
}

func eventually(within seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}

final class CancelableLog<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [Element] = []
    private var once: (@Sendable () -> Void)?
    func append(_ element: Element) { lock.withLock { log.append(element) } }
    var reports: [Element] { lock.withLock { log } }
    var cancelOnce: (@Sendable () -> Void)? {
        get { lock.withLock { defer { once = nil }; return once } }
        set { lock.withLock { once = newValue } }
    }
}
