import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Across volumes", .serialized, .enabled(if: huntCanAttachVolumes, "this host cannot attach a disk image"))
struct CrossVolumeTests {
    @Test(.timeLimit(.minutes(2)))
    func `cross-volume copy, move, trash and Put Back keep the tree`() throws {
        let scratch = HuntScratch("xvol")
        guard let volume = scratch.mountVolume("vol", megabytes: 900) else { Issue.record("hdiutil failed"); return }
        #expect(!filaSameVolume(scratch.root, volume))
        let operations = FileOperations(bootstrapRoot: "")
        for seed: UInt64 in [11, 12] {
            let source = scratch.path("src-\(seed)"), landed = volume + "/src-\(seed)"
            huntBuildTree(at: source, seed: seed, nodes: 40, options: HuntTreeOptions(immutable: false, fifo: false, hardLinks: true))
            let before = huntSnapshot(source)

            #expect(huntRunJob(JobRequest(kind: .copy, sources: [source], destination: volume), operations).code == .success)
            #expect(huntDiff(before, huntSnapshot(landed)).isEmpty && huntLeftoverTemporaries(in: volume).isEmpty)
            huntUnlock(landed)
            _ = huntRunJob(JobRequest(kind: .delete, sources: [landed]), operations)

            #expect(huntRunJob(JobRequest(kind: .move, sources: [source], destination: volume), operations).code == .success)
            #expect(!exists(source) && huntDiff(before, huntSnapshot(landed)).isEmpty)

            let boot = scratch.directory("boot-\(seed)"), relocated = FileOperations(bootstrapRoot: boot), identity = UUID()
            #expect(huntRunJob(JobRequest(kind: .delete, sources: [landed], useTrash: true, trashID: identity), relocated).code == .success)
            let item = FilaTrash.directory(under: boot) + "/src-\(seed)"
            #expect(extendedAttribute(FilaTrash.originAttribute, at: item) == landed)
            #expect(huntRunJob(JobRequest(kind: .restore, sources: [item], trashID: identity), relocated).code == .success)
            #expect(huntDiff(before, huntSnapshot(landed)).isEmpty && !exists(item))
            #expect(huntLeftoverTemporaries(in: FilaTrash.directory(under: boot)).isEmpty && huntLeftoverTemporaries(in: volume).isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func `cross-volume copy keeps a sparse file sparse`() throws {
        let scratch = HuntScratch("xsparse")
        guard let volume = scratch.mountVolume("vol", megabytes: 900) else { Issue.record("hdiutil failed"); return }
        let source = scratch.path("disk.img")
        let fd = open(source, O_CREAT | O_WRONLY, 0o644)
        try #require(fd >= 0)
        _ = lseek(fd, 128 * 1024 * 1024, SEEK_SET)
        _ = "tail".withCString { write(fd, $0, 4) }
        close(fd)
        let sourceBlocks = try #require(metadata(of: source)).st_blocks
        #expect(huntRunJob(JobRequest(kind: .copy, sources: [source], destination: volume), FileOperations(bootstrapRoot: "")).code == .success)
        let copied = try #require(metadata(of: volume + "/disk.img"))
        #expect(copied.st_size == 128 * 1024 * 1024 + 4)
        #expect(Int64(copied.st_blocks) * 512 < 16 * 1024 * 1024, "source \(Int64(sourceBlocks) * 512), copy \(Int64(copied.st_blocks) * 512)")
    }

    @Test(.timeLimit(.minutes(2)))
    func `a copy refused for space publishes nothing and leaves no staging`() throws {
        let scratch = HuntScratch("enospc")
        guard let volume = scratch.mountVolume("tiny", megabytes: 120) else { Issue.record("hdiutil failed"); return }
        huntBuildTree(at: scratch.path("src"), seed: 77, nodes: 30)
        let before = huntSnapshot(scratch.path("src"))
        for kind in [FilaJobKind.copy, .move] {
            let outcome = huntRunJob(JobRequest(kind: kind, sources: [scratch.path("src")], destination: volume), FileOperations(bootstrapRoot: ""))
            #expect(outcome.systemError == ENOSPC && !exists(volume + "/src") && huntLeftoverTemporaries(in: volume).isEmpty)
            #expect(huntDiff(before, huntSnapshot(scratch.path("src"))).isEmpty)
        }
        let boot = volume + "/boot"
        #expect(mkdir(boot, 0o755) == 0)
        #expect(huntRunJob(JobRequest(kind: .delete, sources: [scratch.path("src")], useTrash: true), FileOperations(bootstrapRoot: boot)).code != .success)
        #expect(huntDiff(before, huntSnapshot(scratch.path("src"))).isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: FilaTrash.directory(under: boot))) ?? []).isEmpty)
    }

    @Test(.timeLimit(.minutes(2)))
    func `cancelling a cross-volume move or trash at random points keeps the source whole`() throws {
        let scratch = HuntScratch("xcancel")
        guard let volume = scratch.mountVolume("vol", megabytes: 900) else { Issue.record("hdiutil failed"); return }
        let boot = scratch.directory("boot")
        var random = HuntRandom(seed: 0xCA9C)
        for round in 0 ..< 10 {
            let name = "tree-\(round)", source = volume + "/" + name
            huntBuildTree(at: source, seed: UInt64(round), nodes: 50, options: HuntTreeOptions(resourceFork: true))
            let before = huntSnapshot(source), useTrash = round % 2 == 0
            let request = useTrash
                ? JobRequest(kind: .delete, sources: [source], useTrash: true)
                : JobRequest(kind: .move, sources: [source], destination: scratch.root)
            let job = FileJob(request: request, operations: FileOperations(bootstrapRoot: useTrash ? boot : ""))
            let delay = UInt32.random(in: 0 ..< 40000, using: &random)
            DispatchQueue.global().async { usleep(delay); job.cancel() }
            let outcome = job.run { _ in }
            let landed = useTrash ? FilaTrash.directory(under: boot) + "/" + name : scratch.path(name)
            if outcome.code == .success {
                #expect(!exists(source) && huntDiff(before, huntSnapshot(landed, ignoringXattrs: huntTrashAttributes)).isEmpty)
            } else if exists(landed) {
                #expect(huntDiff(before, huntSnapshot(landed, ignoringXattrs: huntTrashAttributes)).isEmpty)
            } else {
                #expect(huntDiff(before, huntSnapshot(source)).isEmpty)
            }
            #expect(huntLeftoverTemporaries(in: scratch.root).isEmpty && huntLeftoverTemporaries(in: FilaTrash.directory(under: boot)).isEmpty)
        }
    }
}
