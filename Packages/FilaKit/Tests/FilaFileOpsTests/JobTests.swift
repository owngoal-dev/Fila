import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

let filaScratchMountPoint: String = {
    var volume = statfs()
    return statfs("/private/tmp", &volume) == 0 ? filaText(volume.f_mntonname) : "/"
}()
let filaTrashIsReachable = access(filaScratchMountPoint, W_OK) == 0
let filaTrashDirectory = FilaTrash.directory(under: filaScratchMountPoint)
let filaVolumeRootIsReadOnly: Bool = {
    var volume = statfs()
    return statfs("/", &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0
}()

func emptyTestTrash(_ names: [String]) {
    for name in names { unlink(filaTrashDirectory + "/" + name) }
    rmdir(filaTrashDirectory)
}

// Serialized because trash tests share `<mount point>/.fila-trash`.
@Suite("Jobs", .serialized)
struct JobTests {
    let scratch = Scratch()
    let operations = FileOperations(bootstrapRoot: "")

    private func run(_ request: JobRequest, report: @escaping (JobProgress) -> Void = { _ in }) -> FilaFailure {
        FileJob(request: request, operations: operations).run(report: report)
    }

    @Test
    func `A copy keeps extended attributes and leaves a symlink a symlink`() throws {
        scratch.directory("source/nested")
        let file = scratch.file("source/nested/data.bin", contents: "payload")
        setExtendedAttribute("wiki.qaq.fila.test", to: "kept", at: file)
        scratch.link("source/pointer", to: "nested/data.bin")
        scratch.directory("destination")

        #expect(run(JobRequest(kind: .copy, sources: [scratch.path("source")], destination: scratch.path("destination"))).code == .success)
        #expect(extendedAttribute("wiki.qaq.fila.test", at: scratch.path("destination/source/nested/data.bin")) == "kept")
        #expect(FileKind(modeBits: try #require(metadata(of: scratch.path("destination/source/pointer"))).st_mode) == .symbolicLink)
    }

    @Test
    func `Overwriting an existing destination preserves copied metadata`() {
        scratch.directory("destination")
        let source = scratch.file("payload.txt", contents: "new contents")
        setExtendedAttribute("wiki.qaq.fila.test", to: "kept", at: source)
        scratch.file("destination/payload.txt", contents: "stale")

        #expect(run(JobRequest(kind: .copy, sources: [source], destination: scratch.path("destination"), overwrite: true)).code == .success)
        let target = scratch.path("destination/payload.txt")
        #expect(metadata(of: target)?.st_size == 12 && extendedAttribute("wiki.qaq.fila.test", at: target) == "kept")
    }

    @Test
    func `A collision without overwrite fails and changes nothing`() {
        scratch.directory("destination")
        scratch.file("payload.txt", contents: "new")
        scratch.file("destination/payload.txt", contents: "stale")
        let outcome = run(JobRequest(kind: .copy, sources: [scratch.path("payload.txt")], destination: scratch.path("destination")))
        #expect(outcome.systemError == EEXIST && metadata(of: scratch.path("destination/payload.txt"))?.st_size == 5)
    }

    @Test
    func `Copy publishes a replacement inode and leaves existing hard links intact`() throws {
        scratch.directory("destination")
        let source = scratch.file("payload.txt", contents: "replacement")
        let target = scratch.file("destination/payload.txt", contents: "original")
        let previous = scratch.path("previous.txt")
        try #require(link(target, previous) == 0)

        #expect(run(JobRequest(kind: .copy, sources: [source], destination: scratch.path("destination"), overwrite: true)).code == .success)
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "replacement")
        #expect(try String(contentsOfFile: previous, encoding: .utf8) == "original")
        #expect(metadata(of: target)?.st_ino != metadata(of: previous)?.st_ino)
    }

    @Test(arguments: [FilaJobKind.copy, .move])
    func `Copy and move reject an occupied target that appears after preflight`(_ kind: FilaJobKind) throws {
        scratch.directory("destination")
        let source = scratch.file("payload.txt", contents: "source"), target = scratch.path("destination/payload.txt")
        let outcome = run(JobRequest(kind: kind, sources: [source], destination: scratch.path("destination"))) { _ in
            if !exists(target) { scratch.file("destination/payload.txt", contents: "arrived") }
        }
        #expect(outcome.systemError == EEXIST)
        #expect(try String(contentsOfFile: source, encoding: .utf8) == "source")
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "arrived")
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path("destination")) == ["payload.txt"])
    }

    @Test(arguments: [FilaJobKind.copy, .move])
    func `Conflicting or overlapping selections fail before changing any item`(_ kind: FilaJobKind) throws {
        scratch.directory("first"); scratch.directory("second")
        let first = scratch.file("first/payload.txt", contents: "one")
        let second = scratch.file("second/payload.txt", contents: "two")
        let destination = scratch.directory("destination")
        for sources in [[first, second], [first, first], [scratch.path("first"), first]] {
            #expect(run(JobRequest(kind: kind, sources: sources, destination: destination, overwrite: true)).code == .invalidRequest)
            #expect(try String(contentsOfFile: first, encoding: .utf8) == "one" && String(contentsOfFile: second, encoding: .utf8) == "two")
            #expect(try FileManager.default.contentsOfDirectory(atPath: destination).isEmpty)
        }
    }

    @Test(arguments: [FilaJobKind.copy, .move])
    func `Same-directory paste leaves its source intact`(_ kind: FilaJobKind) throws {
        let source = scratch.file("payload.txt", contents: "keep")
        for overwrite in [false, true] {
            let result = run(JobRequest(kind: kind, sources: [source], destination: scratch.root, overwrite: overwrite))
            #expect(result.code == .invalidRequest && result.reason == .sameLocation)
            #expect(try String(contentsOfFile: source, encoding: .utf8) == "keep")
        }
    }

    @Test(arguments: [FilaJobKind.copy, .move])
    func `Same-item and descendant refusals survive aliases`(_ kind: FilaJobKind) throws {
        let source = scratch.file("payload.txt", contents: "keep")
        let alias = scratch.link("alias", to: scratch.root)
        #expect(run(JobRequest(kind: kind, sources: [source], destination: alias)).reason == .sameLocation)
        let destination = scratch.directory("destination"), target = scratch.path("destination/payload.txt")
        #expect(Darwin.link(source, target) == 0)
        #expect(run(JobRequest(kind: kind, sources: [source], destination: destination, overwrite: true)).reason == .sameItem)
        let nested = scratch.directory("tree/nested"), nestedAlias = scratch.link("nested-alias", to: nested)
        #expect(run(JobRequest(kind: kind, sources: [scratch.path("tree")], destination: nestedAlias)).reason == .insideSource)
        #expect(try String(contentsOfFile: source, encoding: .utf8) == "keep" && String(contentsOfFile: target, encoding: .utf8) == "keep")
        #expect(try FileManager.default.contentsOfDirectory(atPath: nested).isEmpty)
    }

    @Test(arguments: [FilaJobKind.copy, .move])
    func `File-folder conflicts reject the whole batch before writes`(_ kind: FilaJobKind) throws {
        let first = scratch.file("first.txt", contents: "first"), source = scratch.file("payload", contents: "keep")
        let destination = scratch.directory("destination")
        scratch.directory("destination/payload")
        for overwrite in [false, true] {
            let result = run(JobRequest(kind: kind, sources: [first, source], destination: destination, overwrite: overwrite))
            #expect(result.reason == .differentItemKinds && !exists(scratch.path("destination/first.txt")))
            #expect(try String(contentsOfFile: first, encoding: .utf8) == "first" && String(contentsOfFile: source, encoding: .utf8) == "keep")
            #expect(metadata(of: scratch.path("destination/payload")).map { $0.st_mode & S_IFMT == S_IFDIR } == true)
        }
    }

    @Test(arguments: [FilaJobKind.copy, .move])
    func `A directory destination may be reached through a symlink`(_ kind: FilaJobKind) throws {
        let destination = scratch.directory("destination"), alias = scratch.link("alias", to: destination)
        let source = scratch.file("payload.txt", contents: "content")
        #expect(run(JobRequest(kind: kind, sources: [source], destination: alias)).code == .success)
        #expect(try String(contentsOfFile: scratch.path("destination/payload.txt"), encoding: .utf8) == "content")
        #expect(metadata(of: alias).map { FileKind(modeBits: $0.st_mode) } == .symbolicLink)
    }

    @Test(arguments: [FilaJobKind.copy, .move])
    func `An approved overwrite never merges a nonempty destination directory`(_ kind: FilaJobKind) throws {
        let source = scratch.directory("tree")
        scratch.file("tree/new.txt", contents: "new")
        let destination = scratch.directory("destination")
        scratch.directory("destination/tree")
        scratch.file("destination/tree/old.txt", contents: "old")
        #expect(run(JobRequest(kind: kind, sources: [source], destination: destination, overwrite: true)).systemError == ENOTEMPTY)
        #expect(try FileManager.default.contentsOfDirectory(atPath: source) == ["new.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path("destination/tree")) == ["old.txt"])
    }

    @Test
    func `Cancelling an overwrite preserves the old destination`() throws {
        scratch.directory("destination")
        let source = scratch.file("payload.txt", contents: "new"), target = scratch.file("destination/payload.txt", contents: "old")
        let job = FileJob(request: JobRequest(kind: .copy, sources: [source], destination: scratch.path("destination"), overwrite: true), operations: operations)
        #expect(job.run { _ in job.cancel() }.code == .cancelled)
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "old" && String(contentsOfFile: source, encoding: .utf8) == "new")
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path("destination")) == ["payload.txt"])
    }

    @Test
    func `A failed publication cleans the temporary tree including copied immutable items`() throws {
        let source = scratch.directory("tree"), file = scratch.file("tree/kept.txt", contents: "source")
        try #require(lchflags(file, UInt32(UF_IMMUTABLE)) == 0)
        defer { lchflags(file, 0) }
        let destination = scratch.directory("destination"), target = scratch.path("destination/tree")
        let outcome = run(JobRequest(kind: .copy, sources: [source], destination: destination)) { _ in
            if !exists(target) { scratch.file("destination/tree", contents: "arrived") }
        }
        #expect(outcome.systemError == EEXIST)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination) == ["tree"])
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "arrived" && hasFlag(UF_IMMUTABLE, at: file))
    }

    @Test
    func `A copy that cannot read part of the tree fails instead of reporting success`() throws {
        scratch.directory("source/readable")
        scratch.file("source/readable/data.bin", contents: "payload")
        scratch.directory("source/locked")
        scratch.file("source/locked/secret.bin", contents: "payload")
        #expect(chmod(scratch.path("source/locked"), 0o000) == 0)
        defer { chmod(scratch.path("source/locked"), 0o755) }
        scratch.directory("destination")
        let outcome = run(JobRequest(kind: .copy, sources: [scratch.path("source")], destination: scratch.path("destination")))
        #expect(outcome.code != .success && outcome.code != .cancelled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path("destination")).isEmpty)
    }

    @Test(.enabled(if: filaVolumeRootIsReadOnly, "the host's volume root is writable"))
    func `A copy into a read-only folder names the destination, not the source`() {
        let name = "fila-readonly-\(UUID().uuidString).txt"
        let outcome = run(JobRequest(kind: .copy, sources: [scratch.file(name, contents: "payload")], destination: "/"))
        #expect(outcome.systemError == EROFS && outcome.path == "/" + name && !exists("/" + name))
    }

    @Test
    func `A cross-volume move never removes what it could not copy`() {
        scratch.directory("tree/inner")
        let payload = scratch.file("tree/payload.txt", contents: "irreplaceable")
        #expect(run(JobRequest(kind: .move, sources: [scratch.path("tree")], destination: scratch.path("tree/inner"))).code != .success)
        #expect(exists(payload))
    }

    @Test
    func `A move on one volume is a rename`() {
        scratch.directory("destination")
        scratch.file("payload.txt", contents: "bytes")
        #expect(run(JobRequest(kind: .move, sources: [scratch.path("payload.txt")], destination: scratch.path("destination"))).code == .success)
        #expect(!exists(scratch.path("payload.txt")) && exists(scratch.path("destination/payload.txt")))
    }

    @Test
    func `A permanent delete takes the link, not what it points at`() {
        let target = scratch.file("target.txt")
        scratch.link("pointer", to: target)
        #expect(run(JobRequest(kind: .delete, sources: [scratch.path("pointer")])).code == .success)
        #expect(!exists(scratch.path("pointer")) && exists(target))
    }

    @Test(.enabled(if: filaTrashIsReachable))
    func `A delete to the trash moves the file there, keeps it, and notes where it came from`() throws {
        defer { emptyTestTrash(["keepsake.txt"]) }
        let doomed = scratch.file("keepsake.txt", contents: "recoverable")
        #expect(run(JobRequest(kind: .delete, sources: [doomed], useTrash: true)).code == .success)
        #expect(!exists(doomed) && metadata(of: filaTrashDirectory + "/keepsake.txt")?.st_size == 11)
        #expect(try extendedAttribute(FilaTrash.originAttribute, at: filaTrashDirectory + "/keepsake.txt") == FilaPath.canonical(doomed))
    }

    @Test(.enabled(if: filaTrashIsReachable))
    func `Two deletes of one name both survive in the trash`() {
        defer { emptyTestTrash(["same-name.txt", "same-name.txt-1"]) }
        scratch.directory("first"); scratch.directory("second")
        let one = scratch.file("first/same-name.txt", contents: "one"), two = scratch.file("second/same-name.txt", contents: "twotwo")
        #expect(run(JobRequest(kind: .delete, sources: [one], useTrash: true)).code == .success)
        #expect(run(JobRequest(kind: .delete, sources: [two], useTrash: true)).code == .success)
        #expect(metadata(of: filaTrashDirectory + "/same-name.txt")?.st_size == 3 && metadata(of: filaTrashDirectory + "/same-name.txt-1")?.st_size == 6)
    }

    @Test
    func `Cancellation at the first progress update is reported before publication`() {
        scratch.directory("source")
        for index in 0 ..< 200 { scratch.file("source/entry-\(index)", contents: "some bytes here") }
        scratch.directory("destination/source")
        let job = FileJob(request: JobRequest(kind: .copy, sources: [scratch.path("source")], destination: scratch.path("destination"), overwrite: true), operations: operations)
        #expect(job.run { _ in job.cancel() }.code == .cancelled)
    }

    @Test
    func `A job cancelled before it starts never touches anything`() {
        let doomed = scratch.file("payload.txt")
        let job = FileJob(request: JobRequest(kind: .delete, sources: [doomed]), operations: operations)
        job.cancel()
        #expect(job.run { _ in }.code == .cancelled && exists(doomed))
    }

    @Test
    func `Progress arrives with unknown totals rather than a counting pre-pass`() {
        scratch.directory("source")
        for index in 0 ..< 30 { scratch.file("source/entry-\(index)", contents: "bytes") }
        scratch.directory("destination/source")
        let seen = Reported()
        #expect(run(JobRequest(kind: .copy, sources: [scratch.path("source")], destination: scratch.path("destination"), overwrite: true), report: { seen.append($0) }).code == .success)
        #expect(!seen.values.isEmpty && seen.values.allSatisfy { $0.bytesTotal == 0 && $0.fraction == nil } && (seen.values.last?.itemsDone ?? 0) > 0)
    }
}

final class Reported: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [JobProgress] = []
    func append(_ progress: JobProgress) { lock.withLock { storage.append(progress) } }
    var values: [JobProgress] { lock.withLock { storage } }
}
