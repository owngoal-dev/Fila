import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Random trees", .serialized)
struct RandomTreeTests {
    private static let seeds: [UInt64] = [1, 2, 3, 5, 8, 13, 21, 34]

    @Test(.timeLimit(.minutes(1)), arguments: seeds)
    func `copy reproduces the tree byte for byte and touches nothing else`(seed: UInt64) {
        let scratch = HuntScratch("copy")
        let sentinel = scratch.file("sentinel", "outside")
        huntBuildTree(at: scratch.path("src"), seed: seed, nodes: 60, options: HuntTreeOptions(immutable: true, fifo: false, sparse: true, acl: true))
        scratch.directory("dst")
        let before = huntSnapshot(scratch.path("src"))
        let outcome = huntRunJob(JobRequest(kind: .copy, sources: [scratch.path("src")], destination: scratch.path("dst")), FileOperations(bootstrapRoot: ""))
        #expect(outcome.code == .success, "seed \(seed): \(outcome)")
        #expect(huntDiff(before, huntSnapshot(scratch.path("src"))).isEmpty, "seed \(seed) source changed")
        #expect(huntDiff(before, huntSnapshot(scratch.path("dst/src"))).isEmpty, "seed \(seed) copy differs")
        #expect(huntLeftoverTemporaries(in: scratch.path("dst")).isEmpty)
        #expect(huntReadAll(sentinel) == Array("outside".utf8))
    }

    @Test(.timeLimit(.minutes(1)), arguments: seeds)
    func `move keeps every node and its metadata`(seed: UInt64) {
        let scratch = HuntScratch("move")
        huntBuildTree(at: scratch.path("src"), seed: seed, nodes: 60, options: HuntTreeOptions(immutable: true, fifo: true, sparse: true))
        scratch.directory("dst")
        let before = huntSnapshot(scratch.path("src"))
        let outcome = huntRunJob(JobRequest(kind: .move, sources: [scratch.path("src")], destination: scratch.path("dst")), FileOperations(bootstrapRoot: ""))
        #expect(outcome.code == .success && !exists(scratch.path("src")), "seed \(seed): \(outcome)")
        #expect(huntDiff(before, huntSnapshot(scratch.path("dst/src"))).isEmpty, "seed \(seed)")
    }

    @Test(.timeLimit(.minutes(1)), arguments: seeds)
    func `trash then Put Back restores the exact tree and clears the record`(seed: UInt64) {
        let scratch = HuntScratch("trash")
        let boot = scratch.directory("boot"), operations = FileOperations(bootstrapRoot: boot)
        scratch.directory("home/other")
        huntBuildTree(at: scratch.path("home/a"), seed: seed, nodes: 30, options: HuntTreeOptions(immutable: true, fifo: true))
        huntBuildTree(at: scratch.path("home/other/a"), seed: seed &+ 99, nodes: 20)
        let roots = [scratch.path("home/a"), scratch.path("home/other/a"), scratch.file("home/loose.txt", "loose")]
        let before = roots.map { huntSnapshot($0) }, identity = UUID()
        #expect(huntRunJob(JobRequest(kind: .delete, sources: roots, useTrash: true, trashID: identity), operations).code == .success)
        for root in roots { #expect(!exists(root)) }

        let trash = FilaTrash.directory(under: boot)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: trash)) ?? []
        #expect(names.count == 3, "\(names)")
        let restored = names.map { name -> String in
            let item = trash + "/" + name
            #expect(extendedAttribute(FilaTrash.jobAttribute, at: item) == identity.uuidString, "\(name)")
            return item
        }
        #expect(huntRunJob(JobRequest(kind: .restore, sources: restored, trashID: identity), operations).code == .success)
        for (root, snapshot) in zip(roots, before) {
            #expect(huntDiff(snapshot, huntSnapshot(root)).isEmpty, "seed \(seed) \(root)")
        }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: trash)) ?? ["?"]).isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: seeds)
    func `permanent delete removes the tree and never follows a link out of it`(seed: UInt64) {
        let scratch = HuntScratch("delete")
        let outside = scratch.directory("outside"), kept = scratch.file("outside/kept", "kept")
        huntBuildTree(at: scratch.path("tree"), seed: seed, nodes: 60, options: HuntTreeOptions(fifo: true, sparse: true))
        _ = symlink(outside, scratch.path("tree/abs-out"))
        _ = symlink("../outside", scratch.path("tree/rel-out"))
        let outcome = huntRunJob(JobRequest(kind: .delete, sources: [scratch.path("tree")]), FileOperations(bootstrapRoot: ""))
        #expect(outcome.code == .success && !exists(scratch.path("tree")))
        #expect(huntReadAll(kept) == Array("kept".utf8))
    }

    @Test
    func `a second trashed item with a 255-byte name gets a usable trash name`() {
        let scratch = HuntScratch("longname"), operations = FileOperations(bootstrapRoot: scratch.directory("boot"))
        let name = String(repeating: "n", count: 255)
        scratch.directory("one"); scratch.directory("two")
        let first = scratch.file("one/" + name, "first"), second = scratch.file("two/" + name, "second")
        #expect(huntRunJob(JobRequest(kind: .delete, sources: [first], useTrash: true), operations).code == .success)
        #expect(huntRunJob(JobRequest(kind: .delete, sources: [second], useTrash: true), operations).code == .success)
        #expect(!exists(second))
    }

    @Test
    func `a shortened trash name stays whole characters and within one component`() {
        let name = String(repeating: "雪", count: 85)
        #expect(FilaTrash.itemName(name, suffix: 0) == name)
        #expect(FilaTrash.itemName(name, suffix: 1) == String(repeating: "雪", count: 84) + "-1")
        #expect(FilaTrash.itemName("short", suffix: 12) == "short-12")
        for suffix in [1, 9, 10, 999] { #expect(FilaTrash.itemName(name, suffix: suffix).utf8.count <= 255) }
    }

    @Test
    func `a cloned file keeps its ACL`() throws {
        let scratch = HuntScratch("acl"), source = scratch.file("guarded.txt", "acl")
        huntSetACL(source)
        let before = try #require(huntACL(source))
        scratch.directory("dst")
        #expect(huntRunJob(JobRequest(kind: .copy, sources: [source], destination: scratch.path("dst")), FileOperations(bootstrapRoot: "")).code == .success)
        #expect(huntACL(scratch.path("dst/guarded.txt")) == before)
    }

    @Test
    func `a copied folder keeps the ACL and setuid bit of everything inside it`() throws {
        let scratch = HuntScratch("acl-tree")
        scratch.directory("tree/inner")
        let file = scratch.file("tree/inner/guarded.txt", "acl"), tool = scratch.file("tree/tool", "#!/bin/sh\n")
        #expect(chmod(tool, 0o4755) == 0)
        huntSetACL(scratch.path("tree/inner")); huntSetACL(file)
        let folderACL = try #require(huntACL(scratch.path("tree/inner"))), fileACL = try #require(huntACL(file))
        scratch.directory("dst")
        #expect(huntRunJob(JobRequest(kind: .copy, sources: [scratch.path("tree")], destination: scratch.path("dst")), FileOperations(bootstrapRoot: "")).code == .success)
        #expect(huntACL(scratch.path("dst/tree/inner")) == folderACL && huntACL(scratch.path("dst/tree/inner/guarded.txt")) == fileACL)
        #expect(metadata(of: scratch.path("dst/tree/tool")).map { $0.st_mode & 0o7777 } == 0o4755)
    }

    @Test
    func `a locked setuid file keeps its bit and its lock, in a folder or alone`() throws {
        let scratch = HuntScratch("setuid-locked")
        scratch.directory("tree")
        let locked = scratch.file("tree/locked-tool", "#!/bin/sh\n"), alone = scratch.file("alone-tool", "#!/bin/sh\n")
        #expect(chmod(locked, 0o4755) == 0 && chflags(locked, UInt32(UF_IMMUTABLE)) == 0 && chmod(alone, 0o2755) == 0)
        defer { _ = chflags(locked, 0); _ = chflags(scratch.path("dst/tree/locked-tool"), 0) }
        scratch.directory("dst")
        #expect(huntRunJob(JobRequest(kind: .copy, sources: [scratch.path("tree"), alone], destination: scratch.path("dst")), FileOperations(bootstrapRoot: "")).code == .success)
        let copied = try #require(metadata(of: scratch.path("dst/tree/locked-tool")))
        #expect(copied.st_mode & 0o7777 == 0o4755 && copied.st_flags & UInt32(UF_IMMUTABLE) != 0)
        #expect(metadata(of: scratch.path("dst/alone-tool")).map { $0.st_mode & 0o7777 } == 0o2755)
    }

    @Test
    func `a fallback folder does not stop the folders after it`() throws {
        let scratch = HuntScratch("fallback-then")
        scratch.directory("piped"); scratch.file("piped/file", "x")
        #expect(mkfifo(scratch.path("piped/pipe"), 0o644) == 0)
        scratch.directory("plain/inner")
        let guarded = scratch.file("plain/inner/guarded.txt", "acl")
        huntSetACL(guarded)
        let acl = try #require(huntACL(guarded))
        scratch.directory("tools")
        let tool = scratch.file("tools/tool", "#!/bin/sh\n")
        #expect(chmod(tool, 0o4755) == 0)
        scratch.directory("dst")
        let job = JobRequest(kind: .copy, sources: [scratch.path("piped"), scratch.path("plain"), scratch.path("tools")], destination: scratch.path("dst"))
        #expect(huntRunJob(job, FileOperations(bootstrapRoot: "")).code == .success)
        var pipe = stat()
        #expect(lstat(scratch.path("dst/piped/pipe"), &pipe) == 0 && pipe.st_mode & S_IFMT == S_IFIFO)
        #expect(huntACL(scratch.path("dst/plain/inner/guarded.txt")) == acl)
        #expect(metadata(of: scratch.path("dst/tools/tool")).map { $0.st_mode & 0o7777 } == 0o4755)
        #expect(huntLeftoverTemporaries(in: scratch.path("dst")).isEmpty)
    }

    @Test(arguments: [1, 2, 3] as [UInt64])
    func `a folder holding a named pipe still copies`(seed: UInt64) {
        let scratch = HuntScratch("fifo-tree")
        huntBuildTree(at: scratch.path("src"), seed: seed, nodes: 40, options: HuntTreeOptions(immutable: true, fifo: true, sparse: true, acl: false))
        #expect(mkfifo(scratch.path("src/pipe"), 0o644) == 0)
        scratch.directory("dst")
        let before = huntSnapshot(scratch.path("src"))
        #expect(huntRunJob(JobRequest(kind: .copy, sources: [scratch.path("src")], destination: scratch.path("dst")), FileOperations(bootstrapRoot: "")).code == .success)
        #expect(huntDiff(before, huntSnapshot(scratch.path("dst/src"))).isEmpty)
        #expect(huntLeftoverTemporaries(in: scratch.path("dst")).isEmpty)
    }

    @Test
    func `copy of a sparse file keeps its holes on the same volume`() throws {
        let scratch = HuntScratch("sparse"), source = scratch.path("sparse.img")
        let fd = open(source, O_CREAT | O_WRONLY, 0o644)
        try #require(fd >= 0)
        _ = lseek(fd, 64 * 1024 * 1024, SEEK_SET)
        _ = "tail".withCString { write(fd, $0, 4) }
        close(fd)
        scratch.directory("dst")
        #expect(huntRunJob(JobRequest(kind: .copy, sources: [source], destination: scratch.path("dst")), FileOperations(bootstrapRoot: "")).code == .success)
        let copied = try #require(metadata(of: scratch.path("dst/sparse.img")))
        #expect(copied.st_size == 64 * 1024 * 1024 + 4 && Int64(copied.st_blocks) * 512 < 8 * 1024 * 1024)
    }
}

// Kernel splits on byte 0x2F; Swift Character joins "/" + combining mark/ZWJ/VS.
@Suite("Path components are bytes, not graphemes")
struct PathComponentTests {
    private let leaders = ["\u{301}", "\u{200D}", "\u{FE0F}"]

    @Test
    func `name and directory split at the last separator byte`() {
        for leader in leaders {
            let path = "/private/tmp/dir/\(leader)file"
            #expect(FilaPath.name(of: path) == "\(leader)file" && FilaPath.directory(of: path) == "/private/tmp/dir")
        }
    }

    @Test
    func `isAncestor sees a child whose name starts with a combining mark`() {
        for leader in leaders { #expect(FilaGuard.isAncestor("/a/tree", of: "/a/tree/\(leader)inner")) }
    }

    @Test
    func `canonical resolves the parent of a combining-mark leaf`() throws {
        let scratch = HuntScratch("grapheme-canon")
        scratch.directory("real")
        _ = symlink(scratch.path("real"), scratch.path("alias"))
        for leader in leaders {
            #expect(try FilaPath.canonical(scratch.path("alias/\(leader)x")) == scratch.path("real/\(leader)x"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `copying a tree into its own combining-mark subfolder is refused`() {
        let scratch = HuntScratch("grapheme-self")
        scratch.directory("tree/\u{301}inner"); scratch.file("tree/payload", "p")
        let outcome = huntRunJob(JobRequest(kind: .copy, sources: [scratch.path("tree")], destination: scratch.path("tree/\u{301}inner")), FileOperations(bootstrapRoot: ""))
        #expect(outcome.reason == .insideSource && !exists(scratch.path("tree/\u{301}inner/tree")))
    }

    @Test
    func `a copied file whose name starts with a combining mark lands in the destination folder`() {
        let scratch = HuntScratch("grapheme-copy")
        scratch.directory("src"); let source = scratch.file("src/\u{301}x", "payload")
        scratch.directory("dst/src")
        #expect(huntRunJob(JobRequest(kind: .copy, sources: [source], destination: scratch.path("dst")), FileOperations(bootstrapRoot: "")).code == .success)
        #expect(exists(scratch.path("dst/\u{301}x")) && !exists(scratch.path("dst/src/\u{301}x")))
    }

    @Test
    func `trash and Put Back of a combining-mark name`() {
        let scratch = HuntScratch("grapheme-trash"), boot = scratch.directory("boot"), operations = FileOperations(bootstrapRoot: boot)
        scratch.directory("home/docs")
        let file = scratch.file("home/docs/\u{301}note", "keep")
        #expect(huntRunJob(JobRequest(kind: .delete, sources: [file], useTrash: true), operations).code == .success)
        let item = FilaTrash.directory(under: boot) + "/\u{301}note"
        #expect(exists(item))
        #expect(huntRunJob(JobRequest(kind: .restore, sources: [item]), operations).code == .success)
        #expect(huntReadAll(file) == Array("keep".utf8))
    }
}
