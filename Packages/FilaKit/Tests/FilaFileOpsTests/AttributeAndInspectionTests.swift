import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Attributes")
struct AttributeWriterTests {
    let scratch = Scratch()
    let operations = FileOperations(bootstrapRoot: "")

    @Test
    func `A recursive change reaches a nested file`() throws {
        scratch.directory("tree/one/two")
        let deep = scratch.file("tree/one/two/leaf.txt", mode: 0o644)
        let shallow = scratch.file("tree/sibling.txt", mode: 0o644)
        try operations.setAttributes(AttributeChange(mode: 0o700, isRecursive: true), at: scratch.path("tree"))
        #expect(permissions(of: deep) == 0o700 && permissions(of: shallow) == 0o700 && permissions(of: scratch.path("tree/one")) == 0o700)
    }

    @Test
    func `A recursive change does not walk through a symlink`() throws {
        scratch.directory("tree"); scratch.directory("outside")
        let outsider = scratch.file("outside/untouched.txt", mode: 0o644)
        scratch.link("tree/escape", to: scratch.path("outside"))
        try operations.setAttributes(AttributeChange(mode: 0o700, isRecursive: true), at: scratch.path("tree"))
        #expect(permissions(of: scratch.path("tree/escape")) == 0o700 && permissions(of: outsider) == 0o644)
    }

    @Test
    func `A recursive change leaves a hard-linked file beneath it alone`() throws {
        scratch.directory("tree"); scratch.directory("outside")
        let shared = scratch.file("outside/shared.txt", mode: 0o644), own = scratch.file("tree/own.txt", mode: 0o644)
        #expect(Darwin.link(shared, scratch.path("tree/planted.txt")) == 0)
        let outcome = try operations.setAttributes(AttributeChange(mode: 0o700, isRecursive: true), at: scratch.path("tree"))
        #expect(permissions(of: own) == 0o700 && permissions(of: shared) == 0o644 && outcome.unchangedSharedFiles == 1)
        let direct = try operations.setAttributes(AttributeChange(mode: 0o600), at: scratch.path("tree/planted.txt"))
        #expect(permissions(of: shared) == 0o600 && direct.unchangedSharedFiles == 0)
    }

    @Test
    func `Times, flags and one extended attribute, each on its own`() throws {
        let file = scratch.file("subject.txt")
        try operations.setAttributes(AttributeChange(modified: 1_234_567), at: file)
        #expect(metadata(of: file)?.st_mtimespec.tv_sec == 1_234_567)
        try operations.setAttributes(AttributeChange(systemFlags: UInt32(UF_HIDDEN)), at: file)
        #expect(hasFlag(UF_HIDDEN, at: file))
        try operations.setAttributes(AttributeChange(extendedAttribute: ("wiki.qaq.fila.test", Data("here".utf8))), at: file)
        #expect(extendedAttribute("wiki.qaq.fila.test", at: file) == "here")
        try operations.setAttributes(AttributeChange(extendedAttribute: ("wiki.qaq.fila.test", nil)), at: file)
        #expect(extendedAttribute("wiki.qaq.fila.test", at: file) == nil)
    }

    @Test
    func `Setting one timestamp leaves the other where it was`() throws {
        let file = scratch.file("subject.txt")
        var times = [timeval(tv_sec: 111_111, tv_usec: 0), timeval(tv_sec: 222_222, tv_usec: 0)]
        #expect(lutimes(file, &times) == 0)
        try operations.setAttributes(AttributeChange(modified: 999_999), at: file)
        let after = try #require(metadata(of: file))
        #expect(after.st_mtimespec.tv_sec == 999_999 && after.st_atimespec.tv_sec == 111_111)
    }

    @Test
    func `A recursive flag change sets and clears only the bits that changed`() throws {
        let tree = scratch.directory("tree"), locked = scratch.file("tree/locked.txt"), marked = scratch.file("tree/marked.txt")
        defer { _ = lchflags(locked, 0) }
        #expect(lchflags(locked, UInt32(UF_IMMUTABLE)) == 0 && lchflags(marked, UInt32(UF_NODUMP | UF_HIDDEN)) == 0 && lchflags(tree, UInt32(UF_NODUMP)) == 0)

        try operations.setAttributes(AttributeChange(systemFlags: UInt32(UF_NODUMP | UF_HIDDEN), isRecursive: true), at: tree)
        #expect(metadata(of: tree)?.st_flags == UInt32(UF_NODUMP | UF_HIDDEN))
        #expect(metadata(of: locked)?.st_flags == UInt32(UF_IMMUTABLE | UF_HIDDEN))
        #expect(metadata(of: marked)?.st_flags == UInt32(UF_NODUMP | UF_HIDDEN))

        try operations.setAttributes(AttributeChange(systemFlags: UInt32(UF_NODUMP), isRecursive: true), at: tree)
        #expect(metadata(of: tree)?.st_flags == UInt32(UF_NODUMP))
        #expect(metadata(of: locked)?.st_flags == UInt32(UF_IMMUTABLE))
        #expect(metadata(of: marked)?.st_flags == UInt32(UF_NODUMP))
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, 1e19, -1e19])
    func `A time that is not a time is refused, not trapped on`(seconds: Double) throws {
        let file = scratch.file("subject.txt"), before = try #require(metadata(of: file))
        let modifiedFailure = #expect(throws: FilaFailure.self) { try operations.setAttributes(AttributeChange(modified: seconds), at: file) }
        let accessedFailure = #expect(throws: FilaFailure.self) { try operations.setAttributes(AttributeChange(accessed: seconds), at: file) }
        #expect(modifiedFailure?.code == .invalidRequest)
        #expect(accessedFailure?.code == .invalidRequest)
        #expect(metadata(of: file)?.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
    }

    @Test
    func `A change on a symlink changes the link, not its target`() throws {
        let target = scratch.file("target.txt", mode: 0o644), link = scratch.link("pointer", to: target)
        try operations.setAttributes(AttributeChange(systemFlags: UInt32(UF_HIDDEN)), at: link)
        #expect(hasFlag(UF_HIDDEN, at: link) && !hasFlag(UF_HIDDEN, at: target))
    }
}

@Suite("Inspection")
struct FileInspectorTests {
    let scratch = Scratch()
    let operations = FileOperations(bootstrapRoot: "")

    @Test
    func `Details come back under the path every decision was made about`() throws {
        scratch.directory("folder"); scratch.file("folder/subject.txt", contents: "12345")
        let details = try operations.details(of: scratch.path("folder/../folder/subject.txt"))
        #expect(details.path == scratch.path("folder/subject.txt") && details.node.name == "subject.txt" && details.node.size == 5 && !details.isDestructionProtected)
    }

    @Test
    func `Details of a symlink describe the link`() throws {
        let target = scratch.file("target.txt"), link = scratch.link("pointer", to: target)
        let details = try operations.details(of: link)
        #expect(details.node.kind == .symbolicLink && details.node.link?.target == target && details.node.link?.resolvedKind == .regular)
    }

    @Test
    func `The guard's verdict ships with the details`() throws {
        let relocated = FileOperations(bootstrapRoot: scratch.root)
        scratch.directory("usr/lib")
        #expect(try relocated.details(of: scratch.path("usr")).isDestructionProtected)
        #expect(try !relocated.details(of: scratch.path("usr/lib")).isDestructionProtected)
    }

    @Test
    func `Extended attributes are listed by name and size, never by value`() throws {
        let file = scratch.file("subject.txt")
        setExtendedAttribute("wiki.qaq.fila.one", to: "abc", at: file)
        setExtendedAttribute("wiki.qaq.fila.two", to: "abcdef", at: file)
        let sizes = Dictionary(uniqueKeysWithValues: try operations.details(of: file).extendedAttributes.map { ($0.name, $0.byteCount) })
        #expect(sizes["wiki.qaq.fila.one"] == 3 && sizes["wiki.qaq.fila.two"] == 6)
        #expect(try operations.extendedAttribute("wiki.qaq.fila.two", at: file) == Data("abcdef".utf8))
    }

    @Test
    func `Volume identity is what says whether a move is a rename`() throws {
        scratch.directory("here")
        let volume = try operations.volumeInfo(for: scratch.path("here"))
        #expect(volume.totalByteCount > 0 && !volume.mountPoint.isEmpty)
        #expect(try volume.deviceIdentifier == operations.volumeInfo(for: scratch.root).deviceIdentifier)
    }

    @Test
    func `Mount table agrees with statfs for the root volume`() throws {
        let volume = try operations.volumeInfo(for: "/")
        let mount = try #require(operations.mountPoints().first { $0.path == volume.mountPoint })
        #expect(mount.device == volume.deviceName && mount.filesystem == volume.filesystemType && mount.isReadOnly == volume.isReadOnly)
    }

    @Test
    func `A descriptor comes back opened, and the daemon read none of it`() throws {
        let descriptor = try operations.open(scratch.file("subject.txt", contents: "abcdef"), flags: O_RDONLY, mode: 0)
        defer { close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: 16)
        #expect(buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, 16) } == 6)
    }

    @Test
    func `A relative path is a client bug, not a path`() {
        let failure = #expect(throws: FilaFailure.self) { _ = try FilaPath.canonical("etc/passwd") }
        #expect(failure?.code == .invalidRequest)
    }
}
