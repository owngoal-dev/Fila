import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Atomic replace")
struct AtomicReplaceTests {
    let scratch = Scratch()
    let operations = FileOperations(bootstrapRoot: "")

    @Test
    func `The original's metadata survives the swap`() throws {
        let target = scratch.file("config.plist", contents: "old", mode: 0o640)
        setExtendedAttribute("wiki.qaq.fila.test", to: "kept", at: target)
        var times = [timeval(tv_sec: 1_000_000, tv_usec: 0), timeval(tv_sec: 1_000_000, tv_usec: 0)]
        #expect(lutimes(target, &times) == 0 && lchflags(target, UInt32(UF_HIDDEN)) == 0)
        let original = try #require(metadata(of: target))
        let temporary = scratch.file("config.plist.new", contents: "new bytes", mode: 0o600)
        try operations.replaceItem(at: target, withTemporary: temporary)

        let replaced = try #require(metadata(of: target))
        #expect(replaced.st_mode & 0o7777 == 0o640 && replaced.st_uid == original.st_uid && replaced.st_gid == original.st_gid)
        #expect(replaced.st_flags & UInt32(UF_HIDDEN) != 0 && extendedAttribute("wiki.qaq.fila.test", at: target) == "kept")
        #expect(replaced.st_size == 9 && !exists(temporary))
    }

    @Test
    func `A save is modified when it was written and created when the original was`() throws {
        let target = scratch.file("notes.txt", contents: "old")
        var old = [timeval(tv_sec: 1_000_000, tv_usec: 0), timeval(tv_sec: 1_000_000, tv_usec: 0)]
        #expect(lutimes(target, &old) == 0)
        var request = attrlist(bitmapcount: u_short(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: attrgroup_t(ATTR_CMN_CRTIME), volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0)
        var created = timespec(tv_sec: 500_000, tv_nsec: 0)
        #expect(setattrlist(target, &request, &created, MemoryLayout<timespec>.size, 0) == 0)

        let temporary = scratch.file("notes.txt.new", contents: "new bytes")
        let staged = try #require(metadata(of: temporary))
        try operations.replaceItem(at: target, withTemporary: temporary)
        let replaced = try #require(metadata(of: target))
        #expect(replaced.st_mtimespec.tv_sec == staged.st_mtimespec.tv_sec && replaced.st_mtimespec.tv_sec > 1_000_000 && replaced.st_birthtimespec.tv_sec == 500_000)
    }

    @Test
    func `A temporary in another directory is refused, not copied`() {
        let target = scratch.file("config.plist", contents: "old")
        scratch.directory("elsewhere")
        let temporary = scratch.file("elsewhere/config.plist.new", contents: "new")
        let failure = #expect(throws: FilaFailure.self) { try operations.replaceItem(at: target, withTemporary: temporary) }
        #expect(failure?.code == .invalidRequest)
        #expect(exists(temporary) && metadata(of: target)?.st_size == 3)
    }

    @Test
    func `Saving a new file applies defaults before publishing it`() throws {
        let temporary = scratch.file("brand-new.txt.tmp", contents: "hello"), target = scratch.path("brand-new.txt")
        try operations.replaceItem(at: target, withTemporary: temporary)
        let info = metadata(of: target)
        #expect(info?.st_size == 5 && permissions(of: target) == 0o777 && info?.st_uid == (geteuid() == 0 ? 501 : getuid()) && !exists(temporary))
    }

    @Test
    func `New item defaults omit chown targets when running unprivileged`() {
        let defaults = AttributeChange.newItemDefaults
        #expect(defaults.mode == 0o777)
        if geteuid() == 0 {
            #expect(defaults.ownerID == 501 && defaults.groupID == 501)
        } else {
            #expect(defaults.ownerID == nil && defaults.groupID == nil)
        }
    }

    @Test
    func `Saving preserves the original access control list`() throws {
        let target = scratch.file("restricted.txt", contents: "old")
        huntSetACL(target)
        let original = try #require(huntACL(target))
        try operations.replaceItem(at: target, withTemporary: scratch.file("restricted.txt.tmp", contents: "new"))
        #expect(huntACL(target) == original)
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "new")
    }

    @Test
    func `Archive replacement applies its mode while retaining destination metadata`() throws {
        let target = scratch.file("script", contents: "old", mode: 0o600)
        setExtendedAttribute("wiki.qaq.fila.test", to: "kept", at: target)
        try operations.replaceItem(at: target, withTemporary: scratch.file("script.tmp", contents: "new", mode: 0o600), permissions: 0o755)
        #expect((metadata(of: target)?.st_mode ?? 0) & 0o777 == 0o755 && extendedAttribute("wiki.qaq.fila.test", at: target) == "kept")
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "new")
    }

    @Test
    func `A save refuses a non-regular staging node and preserves the destination`() throws {
        let target = scratch.file("config", contents: "original"), temporary = scratch.path("config.tmp")
        try #require(mkfifo(temporary, 0o600) == 0)
        #expect(throws: FilaFailure.self) { try operations.replaceItem(at: target, withTemporary: temporary) }
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "original" && (metadata(of: temporary)?.st_mode ?? 0) & S_IFMT == S_IFIFO)
    }

    @Test
    func `A directory at the name is refused as EISDIR, and keeps its entries and the temporary`() throws {
        let target = scratch.directory("config"), inside = scratch.file("config/kept", contents: "entry"), temporary = scratch.file("config.tmp", contents: "new bytes")
        #expect(throws: FilaFailure(errno: EISDIR, path: target)) { try operations.replaceItem(at: target, withTemporary: temporary) }
        #expect((metadata(of: target)?.st_mode ?? 0) & S_IFMT == S_IFDIR)
        #expect(try String(contentsOfFile: inside, encoding: .utf8) == "entry" && String(contentsOfFile: temporary, encoding: .utf8) == "new bytes")
    }
}
