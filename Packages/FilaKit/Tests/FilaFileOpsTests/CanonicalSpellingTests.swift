import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

private let symlinkedTemporaryParent: String? = {
    var parent = NSTemporaryDirectory()
    while parent.count > 1, parent.hasSuffix("/") { parent.removeLast() }
    guard parent.hasPrefix("/var/"), let resolved = try? FilaPath.resolve(parent), resolved != parent else { return nil }
    return parent
}()

// Verify O_NOFOLLOW_ANY operations canonicalize `/var` (a symlink to `/private/var`) before reopening.
@Suite("Paths spelled through /var", .enabled(if: symlinkedTemporaryParent != nil, "no /var-spelled temporary folder on this host"))
struct CanonicalSpellingTests {
    let scratch = Scratch(parent: symlinkedTemporaryParent ?? "/private/tmp")
    let operations = FileOperations(bootstrapRoot: "")

    private func spelled(_ relative: String) -> String {
        (symlinkedTemporaryParent ?? "") + "/" + FilaPath.name(of: scratch.root) + "/" + relative
    }

    @Test
    func `The single-node operations accept the /var spelling`() throws {
        scratch.file("saved.txt", contents: "stale"); scratch.file(".saved.tmp", contents: "fresh")
        try operations.replaceItem(at: spelled("saved.txt"), withTemporary: spelled(".saved.tmp"))
        #expect(try String(contentsOfFile: scratch.path("saved.txt"), encoding: .utf8) == "fresh")

        scratch.file("old.txt")
        try operations.rename(spelled("old.txt"), to: spelled("new.txt"))
        #expect(exists(scratch.path("new.txt")))

        scratch.directory("tree/inner"); scratch.file("tree/inner/leaf.txt", mode: 0o644)
        try operations.setAttributes(AttributeChange(mode: 0o700, isRecursive: true), at: spelled("tree"))
        #expect(permissions(of: scratch.path("tree/inner/leaf.txt")) == 0o700)

        try operations.removeNode(at: spelled("new.txt"), directory: false)
        #expect(!exists(scratch.path("new.txt")))
        scratch.directory("empty")
        try operations.removeEmptyDirectory(at: spelled("empty"))
        #expect(!exists(scratch.path("empty")))
    }

    @Test
    func `Move, delete and trash jobs accept the /var spelling`() {
        let run = { (ops: FileOperations, req: JobRequest) in FileJob(request: req, operations: ops).run { _ in } }
        scratch.directory("destination"); scratch.file("moved.txt")
        #expect(run(operations, JobRequest(kind: .move, sources: [spelled("moved.txt")], destination: spelled("destination"))).code == .success)
        #expect(exists(scratch.path("destination/moved.txt")))

        scratch.file("copied.txt")
        #expect(run(operations, JobRequest(kind: .copy, sources: [spelled("copied.txt")], destination: spelled("destination"))).code == .success)
        #expect(exists(scratch.path("destination/copied.txt")))

        #expect(run(operations, JobRequest(kind: .delete, sources: [spelled("destination/copied.txt")])).code == .success)
        #expect(!exists(scratch.path("destination/copied.txt")))

        let bootstrap = Scratch()
        let trashed = run(FileOperations(bootstrapRoot: bootstrap.root), JobRequest(kind: .delete, sources: [spelled("destination/moved.txt")], useTrash: true, trashID: UUID()))
        #expect(trashed.code == .success && !exists(scratch.path("destination/moved.txt")) && exists(FilaTrash.directory(under: bootstrap.root) + "/moved.txt"))
    }
}
