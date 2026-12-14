import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Relocated daemon write boundary")
struct WritableRootTests {
    let scratch = Scratch()
    var root: String { scratch.path("bootstrap") }
    var operations: FileOperations { FileOperations(bootstrapRoot: root, writableRoot: root) }

    init() {
        scratch.directory("bootstrap")
        scratch.directory("outside")
    }

    private func run(_ request: JobRequest) -> FilaFailure {
        FileJob(request: request, operations: operations).run { _ in }
    }

    @Test
    func `Outside files remain readable but all mutating open flags are refused`() throws {
        let file = scratch.file("outside/keep", contents: "unchanged")
        close(try operations.open(file, flags: O_RDONLY, mode: 0))
        for flags in [O_WRONLY, O_RDWR, O_RDONLY | O_TRUNC, O_RDONLY | O_CREAT, O_WRONLY | O_APPEND] {
            let failure = #expect(throws: FilaFailure.self) { close(try operations.open(file, flags: flags, mode: 0o600)) }
            #expect(failure?.systemError == EROFS)
        }
        #expect(metadata(of: file)?.st_size == 9)
        #expect(try operations.details(of: file).isDestructionProtected)
        #expect(throws: FilaFailure.self) { close(try operations.open(scratch.path("outside/new"), flags: O_CREAT | O_RDONLY, mode: 0o600)) }
        #expect(!exists(scratch.path("outside/new")))
    }

    @Test
    func `Canonical parents, root aliases and component boundaries determine the write scope`() throws {
        let alias = scratch.link("alias", to: root)
        try FileOperations(bootstrapRoot: alias, writableRoot: alias).create(.emptyFile, at: alias + "/allowed")
        #expect(exists(root + "/allowed"))

        scratch.directory("bootstrap-extra")
        scratch.link("bootstrap/escape", to: scratch.path("outside"))
        for path in [scratch.path("bootstrap-extra/new"), root + "/escape/new", root + "/../outside/new"] {
            let failure = #expect(throws: FilaFailure.self) { try operations.create(.emptyFile, at: path) }
            #expect(failure?.systemError == EROFS)
        }
        #expect(!exists(scratch.path("outside/new")) && !exists(scratch.path("bootstrap-extra/new")))
    }

    @Test
    func `Final links can be renamed or removed but never opened for writing`() throws {
        let outside = scratch.file("outside/keep", contents: "unchanged")
        let link = scratch.link("bootstrap/link", to: outside)
        #expect(throws: FilaFailure.self) { close(try operations.open(link, flags: O_WRONLY | O_TRUNC, mode: 0)) }
        try operations.rename(link, to: root + "/renamed")
        #expect(run(JobRequest(kind: .delete, sources: [root + "/renamed"])).code == .success)
        #expect(metadata(of: outside)?.st_size == 9)

        let dangling = scratch.link("bootstrap/dangling", to: scratch.path("outside/missing"))
        #expect(throws: FilaFailure.self) { close(try operations.open(dangling, flags: O_WRONLY | O_CREAT, mode: 0o600)) }
        #expect(!exists(scratch.path("outside/missing")))
    }

    @Test
    func `Creation, metadata, rename and replacement cannot write outside`() throws {
        let outside = scratch.file("outside/keep", contents: "unchanged"), inside = scratch.file("bootstrap/source", contents: "inside")
        for template in [NodeTemplate.directory, .emptyFile, .symbolicLink(target: inside), .hardLink(existing: inside)] {
            #expect(throws: FilaFailure.self) { try operations.create(template, at: scratch.path("outside/new")) }
        }
        #expect(throws: FilaFailure.self) { try operations.setAttributes(AttributeChange(mode: 0o600), at: outside) }
        #expect(permissions(of: outside) == 0o644)
        #expect(throws: FilaFailure.self) { try operations.rename(inside, to: scratch.path("outside/new"), overrideGuard: true) }
        #expect(throws: FilaFailure.self) { try operations.rename(outside, to: root + "/new", overrideGuard: true) }
        let temporary = scratch.file("outside/temp", contents: "replacement")
        #expect(throws: FilaFailure.self) { try operations.replaceItem(at: outside, withTemporary: temporary) }
        #expect(exists(inside) && exists(temporary) && metadata(of: outside)?.st_size == 9 && !exists(scratch.path("outside/new")))
    }

    @Test
    func `Jobs permit read-only imports and preflight every destructive source`() {
        let outside = scratch.file("outside/import", contents: "outside"), inside = scratch.file("bootstrap/keep", contents: "inside")
        #expect(run(JobRequest(kind: .copy, sources: [outside], destination: root)).code == .success)
        #expect(metadata(of: root + "/import")?.st_size == 7)
        #expect(run(JobRequest(kind: .copy, sources: [inside], destination: scratch.path("outside"))).systemError == EROFS)
        #expect(run(JobRequest(kind: .move, sources: [outside], destination: root, overrideGuard: true)).systemError == EROFS)
        #expect(run(JobRequest(kind: .delete, sources: [inside, outside], overrideGuard: true)).systemError == EROFS)
        #expect(exists(inside) && exists(outside) && !exists(scratch.path("outside/keep")))
    }

    @Test
    func `Bootstrap contents are editable but its node survives every override`() {
        scratch.directory("bootstrap/usr/lib")
        #expect(run(JobRequest(kind: .delete, sources: [root + "/usr"])).code == .success)
        #expect(run(JobRequest(kind: .delete, sources: [root], overrideGuard: true)).code == .protectedPath)
        #expect(operations.isDestructionProtected(root) && exists(root))
    }

    @Test
    func `Outside hard links cannot be imported or changed through existing inside names`() throws {
        let outside = scratch.file("outside/shared", contents: "unchanged")
        #expect(throws: FilaFailure.self) { try operations.create(.hardLink(existing: outside), at: root + "/new-link") }
        let shared = root + "/shared"
        try filaCheck(shared) { Darwin.link(outside, shared) }
        #expect(throws: FilaFailure.self) { close(try operations.open(shared, flags: O_WRONLY | O_TRUNC, mode: 0)) }
        #expect(throws: FilaFailure.self) { try operations.setAttributes(AttributeChange(mode: 0o600), at: shared) }
        #expect(throws: FilaFailure.self) { try operations.setAttributes(AttributeChange(mode: 0o700, isRecursive: true), at: root) }
        #expect(permissions(of: outside) == 0o644 && metadata(of: outside)?.st_size == 9)
        #expect(run(JobRequest(kind: .delete, sources: [shared])).code == .success && exists(outside))
    }

    @Test
    func `Hard-linked symlink metadata cannot change through an inside name`() throws {
        let outside = scratch.link("outside/shared-link", to: "target"), inside = root + "/shared-link"
        try filaCheck(inside) { linkat(AT_FDCWD, outside, AT_FDCWD, inside, 0) }
        let before = try #require(metadata(of: outside))
        #expect(before.st_mode & S_IFMT == S_IFLNK && before.st_nlink == 2 && metadata(of: inside)?.st_ino == before.st_ino)
        let failure = #expect(throws: FilaFailure.self) { try operations.setAttributes(AttributeChange(mode: 0o600), at: inside) }
        #expect(failure?.systemError == EROFS)
        let after = metadata(of: outside)
        #expect(after?.st_mode == before.st_mode && after?.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec && after?.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec)
    }

    @Test
    func `Atomic save and copy replace only the inside name of a shared inode`() throws {
        let outside = scratch.file("outside/shared", contents: "original"), target = root + "/shared"
        try filaCheck(target) { Darwin.link(outside, target) }
        try operations.replaceItem(at: target, withTemporary: scratch.file("bootstrap/temp", contents: "replacement"))
        #expect(metadata(of: outside)?.st_size == 8 && metadata(of: target)?.st_size == 11 && metadata(of: outside)?.st_ino != metadata(of: target)?.st_ino)

        let copyTarget = root + "/copy"
        try filaCheck(copyTarget) { Darwin.link(outside, copyTarget) }
        let source = scratch.file("outside/copy", contents: "copied replacement")
        #expect(run(JobRequest(kind: .copy, sources: [source], destination: root, overwrite: true)).code == .success)
        #expect(metadata(of: outside)?.st_size == 8 && metadata(of: copyTarget)?.st_size == 18)

        let sharedTemporary = root + "/shared-temp"
        try filaCheck(sharedTemporary) { Darwin.link(outside, sharedTemporary) }
        #expect(throws: FilaFailure.self) { try operations.replaceItem(at: target, withTemporary: sharedTemporary) }
        #expect(metadata(of: outside)?.st_size == 8 && exists(sharedTemporary))
    }

    @Test
    func `Trash stays within the writable root, notes the origin, and rejects an outside directory link`() {
        let source = scratch.file("bootstrap/first")
        #expect(run(JobRequest(kind: .delete, sources: [source], useTrash: true)).code == .success)
        let trashed = FilaTrash.directory(under: root) + "/first"
        #expect(!exists(source) && exists(trashed) && extendedAttribute(FilaTrash.originAttribute, at: trashed) == source)

        let secondRoot = scratch.directory("second-bootstrap")
        scratch.link("second-bootstrap/" + FilaTrash.directoryName, to: scratch.path("outside"))
        let second = scratch.file("second-bootstrap/keep")
        let restricted = FileOperations(bootstrapRoot: secondRoot, writableRoot: secondRoot)
        #expect(FileJob(request: JobRequest(kind: .delete, sources: [second], useTrash: true), operations: restricted).run { _ in }.code != .success)
        #expect(exists(second) && !exists(scratch.path("outside/keep")))
    }

    @Test
    func `Unconfigured local and rootful backends retain their previous write access`() throws {
        let local = FileOperations(bootstrapRoot: ""), file = scratch.path("outside/local")
        try local.create(.emptyFile, at: file)
        try local.setAttributes(AttributeChange(mode: 0o600), at: file)
        #expect(permissions(of: file) == 0o600)

        let missingRoot = FileOperations(bootstrapRoot: root, writableRoot: scratch.path("missing"))
        #expect(throws: FilaFailure.self) { try missingRoot.create(.emptyFile, at: root + "/refused") }
        #expect(!exists(root + "/refused"))
    }

    @Test
    func `Path checks reject strings that C syscalls would truncate`() {
        let malformed = root + "/\0"
        let failure = #expect(throws: FilaFailure.self) { _ = try operations.resolveForDestruction(malformed, overrideGuard: true) }
        #expect(failure?.code == .invalidRequest)
        #expect(throws: FilaFailure.self) { _ = try FilaPath.resolve(malformed) }
        #expect(exists(root))
    }
}
