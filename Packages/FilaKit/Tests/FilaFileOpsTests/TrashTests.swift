import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

private let trashTestRoots = ["/private/tmp"] + (ProcessInfo.processInfo.environment["FILA_CROSS_VOLUME_TEST_ROOT"].map { [$0] } ?? [])

@Suite("Trash and Put Back")
struct TrashTests {
    @Test(arguments: trashTestRoots)
    func `A tree survives trash and restore with metadata and links`(bootstrapParent: String) throws {
        let source = Scratch(), bootstrap = Scratch(parent: bootstrapParent)
        let operations = FileOperations(bootstrapRoot: bootstrap.root), identity = UUID()
        source.directory("tree/nested")
        let file = source.file("tree/nested/payload", contents: "keep all bytes", mode: 0o640)
        setExtendedAttribute("wiki.qaq.fila.test", to: "metadata", at: file)
        source.link("tree/link", to: "nested/payload")
        source.link("tree/dangling", to: "missing")
        let trash = FilaTrash.directory(under: bootstrap.root) + "/tree"
        let run = { (req: JobRequest) in FileJob(request: req, operations: operations).run { _ in } }

        #expect(run(JobRequest(kind: .delete, sources: [source.path("tree")], useTrash: true, trashID: identity)).code == .success)
        #expect(!exists(source.path("tree")) && extendedAttribute(FilaTrash.originAttribute, at: trash) == source.path("tree"))
        #expect(extendedAttribute(FilaTrash.jobAttribute, at: trash) == identity.uuidString)
        #expect(extendedAttribute("wiki.qaq.fila.test", at: trash + "/nested/payload") == "metadata" && permissions(of: trash + "/nested/payload") == 0o640)
        #expect((metadata(of: trash + "/dangling")?.st_mode ?? 0) & S_IFMT == S_IFLNK)

        #expect(run(JobRequest(kind: .restore, sources: [trash], trashID: identity)).code == .success)
        #expect(!exists(trash))
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "keep all bytes")
        #expect(extendedAttribute("wiki.qaq.fila.test", at: file) == "metadata")
        #expect(extendedAttribute(FilaTrash.originAttribute, at: source.path("tree")) == nil && extendedAttribute(FilaTrash.jobAttribute, at: source.path("tree")) == nil)
        #expect((metadata(of: source.path("tree/link"))?.st_mode ?? 0) & S_IFMT == S_IFLNK)
    }

    @Test(arguments: trashTestRoots)
    func `Colliding trash names restore to their exact origins and refuse replacements`(bootstrapParent: String) throws {
        let source = Scratch(), bootstrap = Scratch(parent: bootstrapParent)
        let operations = FileOperations(bootstrapRoot: bootstrap.root)
        let run = { (req: JobRequest) in FileJob(request: req, operations: operations).run { _ in } }
        source.directory("one"); source.directory("two")
        let first = source.file("one/same", contents: "first"), second = source.file("two/same", contents: "second")
        let identity = UUID(), trash = FilaTrash.directory(under: bootstrap.root)
        #expect(run(JobRequest(kind: .delete, sources: [first, second], useTrash: true, trashID: identity, overwrite: true)).code == .success)
        #expect(try String(contentsOfFile: trash + "/same", encoding: .utf8) == "first" && String(contentsOfFile: trash + "/same-1", encoding: .utf8) == "second")
        #expect(run(JobRequest(kind: .restore, sources: [trash + "/same-1"], trashID: UUID())).code == .notFound)
        source.file("two/same", contents: "new owner")
        #expect(run(JobRequest(kind: .restore, sources: [trash + "/same-1"], overwrite: true)).systemError == EEXIST)
        #expect(try String(contentsOfFile: second, encoding: .utf8) == "new owner" && exists(trash + "/same-1"))
        #expect(unlink(second) == 0)
        #expect(run(JobRequest(kind: .restore, sources: [trash + "/same-1"], trashID: identity)).code == .success)
        #expect(exists(second) && !exists(source.path("two/same-1")) && exists(trash + "/same"))
    }

    @Test
    func `A trash base holds what is deleted, and Put Back finds an app container that moved`() throws {
        let scratch = Scratch(), base = scratch.directory("base"), file = scratch.file("item", contents: "kept")
        let operations = FileOperations(bootstrapRoot: "", trashBase: base)
        let run = { (req: JobRequest) in FileJob(request: req, operations: operations).run { _ in } }
        let trashed = FilaTrash.directory(under: base) + "/item"
        #expect(run(JobRequest(kind: .delete, sources: [file], useTrash: true)).code == .success)
        #expect(!exists(file) && exists(trashed))
        #expect(run(JobRequest(kind: .restore, sources: [trashed])).code == .success)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "kept" && !exists(trashed))

        let old = "/a/Application/0B1D7C0E-0000-4000-8000-000000000001", new = "/a/Application/0B1D7C0E-0000-4000-8000-000000000002"
        #expect(FilaTrash.origin(old + "/Documents/x", movedInto: new) == new + "/Documents/x")
        #expect(FilaTrash.origin("/a/Application/notes/x", movedInto: new) == "/a/Application/notes/x")
        #expect(FilaTrash.origin("/var/mobile/x", movedInto: new) == "/var/mobile/x")
    }

    @Test
    func `Restore refuses malformed origins, missing records, and paths outside a provider root`() throws {
        let scratch = Scratch(), root = scratch.directory("root"), trash = scratch.directory("root/.fila-trash")
        let file = scratch.file("root/.fila-trash/item")
        let operations = FileOperations(bootstrapRoot: "", writableRoot: root)
        let run = { FileJob(request: JobRequest(kind: .restore, sources: [file]), operations: operations).run { _ in } }
        #expect(run().systemError == ENOATTR)
        try operations.setAttributes(AttributeChange(extendedAttribute: (FilaTrash.originAttribute, Data((root + "/name\0truncated").utf8))), at: file)
        #expect(run().code != .success)
        setExtendedAttribute(FilaTrash.originAttribute, to: scratch.path("outside"), at: file)
        #expect(run().systemError == EROFS)
        setExtendedAttribute(FilaTrash.originAttribute, to: trash + "/other", at: file)
        #expect(run().code == .invalidRequest && exists(file) && !exists(scratch.path("outside")))
    }

    @Test(arguments: trashTestRoots)
    func `Cancelled trash leaves the source and existing trash alone`(bootstrapParent: String) {
        let source = Scratch(), bootstrap = Scratch(parent: bootstrapParent), file = source.file("payload")
        let job = FileJob(request: JobRequest(kind: .delete, sources: [file], useTrash: true), operations: FileOperations(bootstrapRoot: bootstrap.root))
        #expect(job.run { _ in job.cancel() }.code == .cancelled && exists(file) && !exists(FilaTrash.directory(under: bootstrap.root) + "/payload"))
    }

    @Test(.enabled(if: trashTestRoots.count > 1 && geteuid() != 0))
    func `A failed cross-volume copy keeps the whole source and cleans staging`() throws {
        let source = Scratch(), bootstrap = try Scratch(parent: #require(trashTestRoots.last))
        #expect(!filaSameVolume(source.root, bootstrap.root))
        source.directory("tree/locked")
        let file = source.file("tree/locked/item", contents: "irreplaceable")
        #expect(chmod(source.path("tree/locked"), 0) == 0)
        defer { chmod(source.path("tree/locked"), 0o755) }
        let result = FileJob(request: JobRequest(kind: .delete, sources: [source.path("tree")], useTrash: true), operations: FileOperations(bootstrapRoot: bootstrap.root)).run { _ in }
        #expect(result.code != .success && exists(source.path("tree")) && chmod(source.path("tree/locked"), 0o755) == 0)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "irreplaceable")
        #expect(try FileManager.default.contentsOfDirectory(atPath: FilaTrash.directory(under: bootstrap.root)).isEmpty)
    }

    @Test(.enabled(if: trashTestRoots.count > 1))
    func `Failed source removal retains a complete trash copy with its origin`() throws {
        let source = Scratch(), bootstrap = try Scratch(parent: #require(trashTestRoots.last))
        #expect(!filaSameVolume(source.root, bootstrap.root))
        source.directory("tree")
        let file = source.file("tree/locked", contents: "recoverable")
        #expect(chflags(file, UInt32(UF_IMMUTABLE)) == 0)
        let trash = FilaTrash.directory(under: bootstrap.root) + "/tree"
        defer { chflags(file, 0); chflags(trash + "/locked", 0) }
        let identity = UUID()
        let result = FileJob(request: JobRequest(kind: .delete, sources: [source.path("tree")], useTrash: true, trashID: identity), operations: FileOperations(bootstrapRoot: bootstrap.root)).run { _ in }
        #expect(result.code != .success)
        #expect(try String(contentsOfFile: trash + "/locked", encoding: .utf8) == "recoverable")
        #expect(extendedAttribute(FilaTrash.originAttribute, at: trash) == source.path("tree") && extendedAttribute(FilaTrash.jobAttribute, at: trash) == identity.uuidString && exists(file))
    }
}
