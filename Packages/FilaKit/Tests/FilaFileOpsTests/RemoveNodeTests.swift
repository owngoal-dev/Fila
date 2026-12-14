import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Removing one node")
struct RemoveNodeTests {
    let scratch = Scratch()
    let operations = FileOperations(bootstrapRoot: "")

    @Test
    func `A file is unlinked and an empty directory is removed`() throws {
        let file = scratch.file("one.txt"), directory = scratch.directory("empty")
        try operations.removeNode(at: file, directory: false)
        try operations.removeNode(at: directory, directory: true)
        #expect(!exists(file) && !exists(directory))
    }

    @Test
    func `A directory with entries is refused and keeps every entry`() {
        scratch.directory("full"); scratch.file("full/keep.txt")
        let failure = #expect(throws: FilaFailure.self) { try operations.removeNode(at: scratch.path("full"), directory: true) }
        #expect(failure?.systemError == ENOTEMPTY)
        #expect(exists(scratch.path("full/keep.txt")))
    }

    @Test
    func `A name whose kind is not the one verified is left alone`() {
        scratch.directory("folder"); scratch.file("plain.txt")
        let folderFailure = #expect(throws: FilaFailure.self) { try operations.removeNode(at: scratch.path("folder"), directory: false) }
        #expect(folderFailure?.systemError == EISDIR)
        #expect(exists(scratch.path("folder")))
        #expect(symlink(scratch.path("folder"), scratch.path("folder-link")) == 0)
        let linkFailure = #expect(throws: FilaFailure.self) { try operations.removeNode(at: scratch.path("folder-link"), directory: true) }
        #expect(linkFailure?.systemError == ENOTDIR)
        #expect(exists(scratch.path("folder-link")))
        let fileFailure = #expect(throws: FilaFailure.self) { try operations.removeNode(at: scratch.path("plain.txt"), directory: true) }
        #expect(fileFailure?.systemError == ENOTDIR)
        #expect(exists(scratch.path("plain.txt")))
    }

    @Test
    func `Removing a link removes the link and keeps its target`() throws {
        let target = scratch.file("target.txt", contents: "kept"), link = scratch.link("pointer", to: target)
        try operations.removeNode(at: link, directory: false)
        #expect(metadata(of: link) == nil && metadata(of: target)?.st_size == 4)

        scratch.directory("realdir")
        let directoryLink = scratch.link("dirpointer", to: scratch.path("realdir"))
        try operations.removeNode(at: directoryLink, directory: false)
        #expect(metadata(of: directoryLink) == nil && exists(scratch.path("realdir")))
    }

    @Test(.enabled(if: getuid() != 0, "root reads every directory"))
    func `A folder that may be searched but not listed still takes changes inside it`() throws {
        scratch.directory("dropbox")
        let file = scratch.file("dropbox/one.txt")
        scratch.file("dropbox/two.txt")
        #expect(chmod(scratch.path("dropbox"), 0o300) == 0)
        defer { chmod(scratch.path("dropbox"), 0o755) }
        try operations.setAttributes(AttributeChange(mode: 0o600), at: scratch.path("dropbox/two.txt"))
        try operations.rename(scratch.path("dropbox/two.txt"), to: scratch.path("dropbox/three.txt"))
        try operations.removeNode(at: file, directory: false)
        #expect(!exists(file) && permissions(of: scratch.path("dropbox/three.txt")) == 0o600)
    }

    @Test
    func `The guard refuses a protected node`() {
        let failure = #expect(throws: FilaFailure.self) { try operations.removeNode(at: "/", directory: true) }
        #expect(failure?.code == .protectedPath)
    }
}
