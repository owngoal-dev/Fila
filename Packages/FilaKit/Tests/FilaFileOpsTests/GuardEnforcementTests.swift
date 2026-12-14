import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

@Suite("The guard, enforced")
struct GuardEnforcementTests {
    let scratch = Scratch()
    var operations: FileOperations { FileOperations(bootstrapRoot: scratch.root) }

    private func run(_ request: JobRequest) -> FilaFailure {
        FileJob(request: request, operations: operations).run { _ in }
    }

    @Test
    func `A protected node cannot be deleted`() {
        scratch.directory("usr/lib")
        #expect(run(JobRequest(kind: .delete, sources: [scratch.path("usr")])).code == .protectedPath && exists(scratch.path("usr")))
    }

    @Test
    func `A protected node cannot be moved away`() {
        scratch.directory("usr"); scratch.directory("elsewhere")
        #expect(throws: FilaFailure.self) { try operations.rename(scratch.path("usr"), to: scratch.path("elsewhere/usr")) }
        #expect(exists(scratch.path("usr")))
    }

    @Test
    func `A protected node cannot be replaced`() {
        scratch.directory("usr"); scratch.file("usr-new")
        let failure = #expect(throws: FilaFailure.self) { try operations.replaceItem(at: scratch.path("usr"), withTemporary: scratch.path("usr-new")) }
        #expect(failure?.code == .protectedPath)
    }

    @Test
    func `Everything one level inside a protected node stays editable`() throws {
        scratch.directory("usr/lib"); scratch.file("usr/lib/keep"); scratch.file("usr/lib/doomed"); scratch.directory("elsewhere")
        try operations.rename(scratch.path("usr/lib/keep"), to: scratch.path("elsewhere/keep"))
        #expect(exists(scratch.path("elsewhere/keep")))
        #expect(run(JobRequest(kind: .delete, sources: [scratch.path("usr/lib/doomed")])).code == .success && !exists(scratch.path("usr/lib/doomed")))
    }

    @Test
    func `The override releases a protected node`() {
        scratch.directory("usr/lib")
        #expect(run(JobRequest(kind: .delete, sources: [scratch.path("usr")], overrideGuard: true)).code == .success && !exists(scratch.path("usr")))
    }

    @Test
    func `The override does not release the volume root`() {
        let failure = #expect(throws: FilaFailure.self) { _ = try operations.resolveForDestruction("/", overrideGuard: true) }
        #expect(failure?.code == .protectedPath)
    }

    @Test
    func `The override does not release the bootstrap root`() {
        let failure = #expect(throws: FilaFailure.self) { _ = try operations.resolveForDestruction(scratch.root, overrideGuard: true) }
        #expect(failure?.code == .protectedPath && exists(scratch.root))
    }

    @Test
    func `The override does not release what contains the bootstrap root either`() {
        let parent = FilaPath.directory(of: scratch.root)
        let failure = #expect(throws: FilaFailure.self) { _ = try operations.resolveForDestruction(parent, overrideGuard: true) }
        #expect(failure?.code == .protectedPath && exists(parent))
    }

    @Test
    func `A symlink to a protected node is judged by what it points at`() {
        scratch.directory("usr")
        let link = scratch.link("usr-link", to: scratch.path("usr"))
        #expect(run(JobRequest(kind: .delete, sources: [link])).code == .protectedPath && exists(link))
    }

    @Test
    func `A symlink to an ordinary node is still deletable, and only the link goes`() {
        let target = scratch.file("ordinary.txt"), link = scratch.link("ordinary-link", to: target)
        #expect(run(JobRequest(kind: .delete, sources: [link])).code == .success && !exists(link) && exists(target))
    }

    @Test
    func `A temporary that is a protected node cannot be renamed away by a replace`() {
        scratch.directory("usr")
        let failure = #expect(throws: FilaFailure.self) { try operations.replaceItem(at: scratch.path("usr-x"), withTemporary: scratch.path("usr")) }
        #expect(failure?.code == .protectedPath)
        #expect(exists(scratch.path("usr")) && !exists(scratch.path("usr-x")))
    }

    @Test
    func `A job refuses before it destroys the items it would have reached first`() {
        scratch.directory("usr"); scratch.file("first", contents: "stale")
        scratch.directory("source/usr"); scratch.file("source/first", contents: "fresh bytes")
        #expect(run(JobRequest(kind: .copy, sources: [scratch.path("source/first"), scratch.path("source/usr")], destination: scratch.root, overwrite: true)).code == .protectedPath)
        #expect(metadata(of: scratch.path("first"))?.st_size == 5)
    }

    @Test
    func `A destination inside its own source is refused, not recursed into`() {
        scratch.directory("tree/inner"); scratch.file("tree/payload.txt")
        #expect(run(JobRequest(kind: .copy, sources: [scratch.path("tree")], destination: scratch.path("tree/inner"))).systemError == EINVAL)
        #expect(!exists(scratch.path("tree/inner/tree")))
    }

    @Test
    func `A path that walks in through .. is judged after the kernel resolves it`() {
        scratch.directory("usr/lib")
        #expect(throws: FilaFailure.self) { _ = try operations.resolveForDestruction(scratch.path("usr/lib/../../usr")) }
    }

    @Test
    func `Overwriting a protected node is destroying it`() {
        scratch.directory("usr"); scratch.directory("source"); scratch.file("source/usr")
        #expect(run(JobRequest(kind: .copy, sources: [scratch.path("source/usr")], destination: scratch.root, overwrite: true)).code == .protectedPath)
    }

    @Test
    func `Copying out of a protected node is not destruction and is allowed`() {
        scratch.directory("usr"); scratch.file("usr/payload", contents: "bytes"); scratch.directory("out")
        #expect(run(JobRequest(kind: .copy, sources: [scratch.path("usr")], destination: scratch.path("out"))).code == .success)
        #expect(exists(scratch.path("out/usr/payload")))
    }
}
