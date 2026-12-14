import Darwin
@testable import FilaClient
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Directory bulk reader")
struct DirectoryBulkReaderTests {
    let scratch = LocalScratch()

    private func open(_ path: String) throws -> DirectoryDescriptor {
        let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NONBLOCK)
        try #require(descriptor >= 0, "open \(path): \(String(cString: strerror(errno)))")
        return DirectoryDescriptor(descriptor: descriptor)
    }

    private func readAll(_ path: String, resolveLink: (@Sendable (String) async -> FileKind?)? = nil) async throws -> [[FileNode]] {
        var batches: [[FileNode]] = []
        for try await batch in try DirectoryBulkReader.entries(in: open(path), path: path, resolveLink: resolveLink) { batches.append(batch) }
        return batches
    }

    private func expectMatchesStat(_ node: FileNode, at path: String) {
        var expected = stat()
        #expect(lstat(path, &expected) == 0, "\(node.name)")
        #expect(node.kind == FileKind(modeBits: expected.st_mode) && node.mode == expected.st_mode, "\(node.name)")
        #expect(node.ownerID == expected.st_uid && node.groupID == expected.st_gid && node.inode == expected.st_ino, "\(node.name)")
        #expect(node.systemFlags == expected.st_flags && node.size == Int64(expected.st_size) && node.allocatedSize == Int64(expected.st_blocks) * 512, "\(node.name)")
        #expect(abs(node.modified - seconds(expected.st_mtimespec)) < 0.001 && abs(node.accessed - seconds(expected.st_atimespec)) < 0.001 && abs(node.created - seconds(expected.st_birthtimespec)) < 0.001, "\(node.name)")
        if node.kind != .directory { #expect(node.linkCount == UInt64(expected.st_nlink), "\(node.name)") }
    }

    private func seconds(_ time: timespec) -> Double { Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000 }

    @Test
    func `Every entry reads as lstat describes it, whatever its kind`() async throws {
        let root = scratch.directory("mixed")
        let file = scratch.file("mixed/notes.txt", contents: String(repeating: "x", count: 1234))
        scratch.directory("mixed/folder"); scratch.file("mixed/.dotfile")
        symlink("notes.txt", scratch.path("mixed/to-notes")); symlink("folder", scratch.path("mixed/to-folder")); symlink("nowhere", scratch.path("mixed/dangling"))
        mkfifo(scratch.path("mixed/pipe"), 0o600)
        chflags(scratch.file("mixed/flagged"), UInt32(UF_HIDDEN)); chmod(file, 0o640)

        let nodes = try await readAll(root).flatMap(\.self)
        let byName = Dictionary(uniqueKeysWithValues: nodes.map { ($0.name, $0) })
        #expect(Set(byName.keys) == ["notes.txt", "folder", ".dotfile", "to-notes", "to-folder", "dangling", "pipe", "flagged"])
        for node in nodes { expectMatchesStat(node, at: scratch.path("mixed/\(node.name)")) }
        #expect(byName["notes.txt"]?.size == 1234 && byName["flagged"]?.isHidden == true && byName[".dotfile"]?.isHidden == true && byName["notes.txt"]?.isHidden == false)
        #expect(byName["to-notes"]?.link == SymbolicLink(target: "notes.txt", resolvedKind: .regular))
        #expect(byName["to-folder"]?.link == SymbolicLink(target: "folder", resolvedKind: .directory) && byName["to-folder"]?.isNavigable == true)
        #expect(byName["dangling"]?.link == SymbolicLink(target: "nowhere", resolvedKind: nil) && byName["dangling"]?.link?.isBroken == true && byName["pipe"]?.kind == .fifo)
    }

    @Test
    func `A volume that lacks an attribute leaves every other field where it is`() async throws {
        let null = try #require(try await readAll("/dev").flatMap(\.self).first { $0.name == "null" })
        var expected = stat()
        #expect(lstat("/dev/null", &expected) == 0)
        #expect(null.kind == .characterDevice && null.mode == expected.st_mode && null.ownerID == expected.st_uid && null.groupID == expected.st_gid)
        #expect(null.inode == expected.st_ino && null.size == Int64(expected.st_size) && null.created == 0)
    }

    @Test
    func `A name that is not UTF-8 still appears, repaired, as the daemon lists it`() async throws {
        let root = scratch.directory("bytes")
        let raw: [UInt8] = Array(root.utf8) + [0x2F, 0x62, 0xFF, 0x61, 0x64, 0x00]
        let descriptor = raw.withUnsafeBufferPointer { $0.withMemoryRebound(to: CChar.self) { Darwin.open($0.baseAddress!, O_CREAT | O_WRONLY, 0o644) } }
        guard descriptor >= 0 else { return }
        close(descriptor)
        let names = try await readAll(root).flatMap(\.self).map(\.name)
        #expect(names.count == 1 && names.first?.hasPrefix("b") == true && names.first?.hasSuffix("ad") == true && names.first?.contains("\u{FFFD}") == true)
    }

    @Test
    func `A long directory streams in batches with no entry twice`() async throws {
        let root = scratch.directory("many")
        for index in 0 ..< 1500 { scratch.file("many/entry-\(index)", contents: "") }
        let batches = try await readAll(root), names = batches.flatMap(\.self).map(\.name)
        #expect(batches.count > 1 && names.count == 1500 && Set(names).count == 1500)
    }

    @Test
    func `The reader stops once it has yielded past the limit`() async throws {
        let root = scratch.directory("capped")
        for index in 0 ..< 1500 { scratch.file("capped/entry-\(index)", contents: "") }
        var yielded = 0, batches = 0
        for try await batch in try DirectoryBulkReader.entries(in: open(root), path: root, limit: 100) { yielded += batch.count; batches += 1 }
        #expect(batches == 1 && yielded > 100 && yielded < 1500)
        #expect(try await DirectoryBulkReader.entries(in: open(root), path: root, limit: 1500).reduce(into: 0) { $0 += $1.count } == 1500)
    }

    @Test
    func `A mount point reads as the mounted volume, as the daemon listed it`() async throws {
        let parent = "/System/Volumes"
        let data = try #require(try await readAll(parent).flatMap(\.self).first { $0.name == "Data" })
        var mounted = stat()
        #expect(stat("\(parent)/Data", &mounted) == 0)
        #expect(data.kind == .directory && data.inode == mounted.st_ino && data.ownerID == mounted.st_uid && data.linkCount == UInt64(mounted.st_nlink))
        #expect(abs(data.created - seconds(mounted.st_birthtimespec)) < 0.001 && abs(data.modified - seconds(mounted.st_mtimespec)) < 0.001)
    }

    @Test(.enabled(if: geteuid() != 0))
    func `A link into a folder this process cannot enter is resolved through the backend`() async throws {
        let root = scratch.directory("links")
        scratch.directory("links/locked"); scratch.file("links/locked/secret", contents: "s")
        symlink("locked/secret", scratch.path("links/into-locked")); symlink("nowhere", scratch.path("links/dangling"))
        chmod(scratch.path("links/locked"), 0)
        defer { chmod(scratch.path("links/locked"), 0o755) }

        #expect(try await readAll(root).flatMap(\.self).first { $0.name == "into-locked" }?.link == SymbolicLink(target: "locked/secret", resolvedKind: nil))
        let asked = LockedBox<[String]>([])
        let resolved = try await readAll(root) { name in asked.mutate { $0.append(name) }; return .regular }.flatMap(\.self)
        #expect(resolved.first { $0.name == "into-locked" }?.link?.resolvedKind == .regular && asked.value == ["into-locked"])
    }

    @Test
    func `Letting go of the stream closes the descriptor`() async throws {
        let root = scratch.directory("abandoned")
        for index in 0 ..< 3000 { scratch.file("abandoned/entry-\(index)", contents: "") }
        let directory = try open(root)
        do {
            var iterator = DirectoryBulkReader.entries(in: directory, path: root).makeAsyncIterator()
            #expect(try await iterator.next()?.isEmpty == false)
        }
        for _ in 0 ..< 100 where directory.fileDescriptor >= 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(directory.fileDescriptor == -1)
    }

    @Test(.enabled(if: geteuid() != 0))
    func `A directory the process may not search fails before any entry, with the errno`() async throws {
        let root = scratch.directory("sealed")
        scratch.file("sealed/inside", contents: "")
        chmod(root, 0o400)
        defer { chmod(root, 0o755) }
        let directory = try open(root)
        var delivered = 0, failure: FilaFailure?
        do {
            for try await batch in DirectoryBulkReader.entries(in: directory, path: root) { delivered += batch.count }
        } catch let refused as FilaFailure {
            failure = refused
        }
        #expect(delivered == 0 && failure?.systemError == EACCES && failure?.code == .notPermitted && directory.fileDescriptor == -1)
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
