import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Races and cancellation", .serialized)
struct DecisionRaceTests {
    @Test(.timeLimit(.minutes(1)))
    func `cancelling a multi-item copy publishes only complete items`() {
        let scratch = HuntScratch("cancel-copy")
        var sources: [String] = [], snapshots: [String: [String: HuntEntry]] = [:]
        for index in 0 ..< 8 {
            let source = scratch.path("item-\(index)")
            huntBuildTree(at: source, seed: UInt64(100 + index), nodes: 25)
            sources.append(source); snapshots[source] = huntSnapshot(source)
        }
        var random = HuntRandom(seed: 0xC0C0)
        for round in 0 ..< 15 {
            let destination = scratch.directory("dst-\(round)")
            let job = FileJob(request: JobRequest(kind: .copy, sources: sources, destination: destination), operations: FileOperations(bootstrapRoot: ""))
            let delay = UInt32.random(in: 0 ..< 3000, using: &random)
            DispatchQueue.global().async { usleep(delay); job.cancel() }
            let outcome = job.run { _ in }
            #expect(outcome.code == .success || outcome.code == .cancelled, "round \(round): \(outcome)")
            for source in sources {
                let landed = destination + "/" + FilaPath.name(of: source)
                if exists(landed) { #expect(huntDiff(snapshots[source]!, huntSnapshot(landed)).isEmpty, "round \(round)") }
                #expect(huntDiff(snapshots[source]!, huntSnapshot(source)).isEmpty)
            }
            #expect(huntLeftoverTemporaries(in: destination).isEmpty, "round \(round)")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `two trash jobs racing on the same names keep every item and its origin`() throws {
        let scratch = HuntScratch("trash-race"), boot = scratch.directory("boot"), operations = FileOperations(bootstrapRoot: boot)
        let files = (0 ..< 16).map { folder -> String in
            scratch.directory("f\(folder)")
            return scratch.file("f\(folder)/same.txt", "payload \(folder)")
        }
        let group = DispatchGroup(), lock = NSLock()
        var outcomes: [FilaFailure] = []
        for half in [Array(files[0 ..< 8]), Array(files[8...])] {
            group.enter()
            DispatchQueue.global().async {
                for file in half {
                    let outcome = huntRunJob(JobRequest(kind: .delete, sources: [file], useTrash: true), operations)
                    lock.withLock { outcomes.append(outcome) }
                }
                group.leave()
            }
        }
        group.wait()
        #expect(outcomes.allSatisfy { $0.code == .success })
        let trash = FilaTrash.directory(under: boot), names = try FileManager.default.contentsOfDirectory(atPath: trash)
        #expect(names.count == files.count)
        for name in names {
            let item = trash + "/" + name
            let origin = try #require(extendedAttribute(FilaTrash.originAttribute, at: item))
            let index = try #require(Int((((origin as NSString).deletingLastPathComponent as NSString).lastPathComponent).dropFirst()))
            #expect(huntReadAll(item) == Array("payload \(index)".utf8))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `a replace racing a delete never leaves a partial or foreign file`() {
        let scratch = HuntScratch("replace-race"), operations = FileOperations(bootstrapRoot: "")
        let target = scratch.file("doc.txt", String(repeating: "A", count: 50000))
        let stop = StopSignal()
        let deleter = Thread { while !stop.isRaised { _ = huntRunJob(JobRequest(kind: .delete, sources: [target]), operations) } }
        deleter.start()
        let fills = Array("BCDEFG".utf8)
        for index in 0 ..< 400 {
            let temporary = scratch.file(".fila-tmp-\(index)", bytes: [UInt8](repeating: fills[index % fills.count], count: 50000))
            do { try operations.replaceItem(at: target, withTemporary: temporary) } catch { unlink(temporary) }
            if let bytes = huntReadAll(target), !bytes.isEmpty {
                #expect(bytes.count == 50000 && Set(bytes).count == 1, "torn content at \(index)")
            }
        }
        stop.raise()
        while !deleter.isFinished { usleep(1000) }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: scratch.root)) ?? []).filter { $0.hasPrefix(".fila-tmp-") }.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func `overlapping copy and delete jobs on one tree do not touch anything outside it`() {
        let scratch = HuntScratch("overlap"), outside = scratch.directory("outside")
        huntBuildTree(at: outside + "/keep", seed: 4242, nodes: 30)
        let keep = huntSnapshot(outside + "/keep"), operations = FileOperations(bootstrapRoot: "")
        for round in 0 ..< 20 {
            let tree = scratch.path("tree-\(round)"), destination = scratch.directory("dst-\(round)")
            huntBuildTree(at: tree, seed: UInt64(round), nodes: 40)
            _ = symlink(outside, tree + "/escape")
            let group = DispatchGroup()
            group.enter(); DispatchQueue.global().async { _ = huntRunJob(JobRequest(kind: .copy, sources: [tree], destination: destination), operations); group.leave() }
            group.enter(); DispatchQueue.global().async { usleep(UInt32(round * 50)); _ = huntRunJob(JobRequest(kind: .delete, sources: [tree]), operations); group.leave() }
            group.wait()
            #expect(huntLeftoverTemporaries(in: destination).isEmpty && huntDiff(keep, huntSnapshot(outside + "/keep")).isEmpty)
        }
    }

    @Test
    func `a parent swapped for a symlink after the guard decided does not redirect a delete onto a protected node`() {
        let scratch = HuntScratch("swap"), boot = scratch.directory("boot"), protected = scratch.directory("boot/usr")
        scratch.file("boot/usr/libsystem", "irreplaceable")
        scratch.directory("work/usr"); scratch.file("work/usr/scratch-file", "disposable")
        let operations = FileOperations(bootstrapRoot: boot)
        #expect(operations.isDestructionProtected(protected) && !operations.isDestructionProtected(scratch.path("work/usr")))
        var swapped = false
        _ = huntRunJob(JobRequest(kind: .delete, sources: [scratch.path("work/usr")]), operations) { _, _ in
            guard !swapped else { return }; swapped = true
            _ = rename(scratch.path("work"), scratch.path("work-was")); _ = symlink(boot, scratch.path("work"))
        }
        #expect(swapped && exists(protected) && huntReadAll(protected + "/libsystem") == Array("irreplaceable".utf8))
    }

    @Test
    func `a parent swapped after the guard decided does not redirect a trash onto a protected node`() {
        let scratch = HuntScratch("swap-trash"), boot = scratch.directory("boot"), protected = scratch.directory("boot/Library")
        scratch.file("boot/Library/prefs", "irreplaceable"); scratch.directory("work/Library")
        var swapped = false
        _ = huntRunJob(JobRequest(kind: .delete, sources: [scratch.path("work/Library")], useTrash: true), FileOperations(bootstrapRoot: boot)) { _, _ in
            guard !swapped else { return }; swapped = true
            _ = rename(scratch.path("work"), scratch.path("work-was")); _ = symlink(boot, scratch.path("work"))
        }
        #expect(swapped && exists(protected))
    }

    @Test
    func `a parent swapped after the guard decided does not redirect a replacing copy`() {
        let scratch = HuntScratch("swap-copy"), source = scratch.file("doc.txt", "new contents")
        scratch.directory("work/dst"); scratch.file("work/dst/doc.txt", "approved to replace")
        scratch.directory("elsewhere/dst"); let victim = scratch.file("elsewhere/dst/doc.txt", "never seen by the guard")
        var swapped = false
        let request = JobRequest(kind: .copy, sources: [source], destination: scratch.path("work/dst"), overwrite: true)
        let outcome = huntRunJob(request, FileOperations(bootstrapRoot: "")) { _, _ in
            guard !swapped else { return }; swapped = true
            _ = rename(scratch.path("work"), scratch.path("work-was")); _ = symlink(scratch.path("elsewhere"), scratch.path("work"))
        }
        #expect(swapped && outcome.code != .success)
        #expect(huntReadAll(victim) == Array("never seen by the guard".utf8))
        #expect(huntLeftoverTemporaries(in: scratch.path("elsewhere/dst")).isEmpty)
        #expect(huntReadAll(scratch.path("work-was/dst/doc.txt")) == Array("approved to replace".utf8))
    }

    @Test(.timeLimit(.minutes(1)))
    func `a recursive chmod never reaches outside its tree while a folder is swapped for a link`() throws {
        let scratch = HuntScratch("chmod-race"), outside = scratch.directory("outside"), tree = scratch.directory("tree")
        for index in 0 ..< 30 { scratch.file("outside/f\(index)", "x", mode: 0o644) }
        for folder in 0 ..< 40 {
            scratch.directory("tree/d\(folder)/sub")
            for index in 0 ..< 30 { scratch.file("tree/d\(folder)/sub/f\(index)", "x", mode: 0o644) }
        }
        let operations = FileOperations(bootstrapRoot: ""), stop = StopSignal()
        let swapper = Thread {
            var flip = false
            while !stop.isRaised {
                let victim = tree + "/d\(Int.random(in: 0 ..< 40))/sub"
                if !flip, rename(victim, victim + "-real") == 0 {
                    _ = symlink(outside, victim); usleep(50); _ = unlink(victim); _ = rename(victim + "-real", victim)
                }
                flip.toggle()
            }
        }
        swapper.start()
        let deadline = Date().addingTimeInterval(3)
        var mode: mode_t = 0o755
        while Date() < deadline {
            mode = mode == 0o755 ? 0o751 : 0o755
            _ = try? operations.setAttributes(AttributeChange(mode: mode, isRecursive: true), at: tree)
            let touched = (0 ..< 30).filter { permissions(of: outside + "/f\($0)") != 0o644 }
            if !touched.isEmpty { Issue.record("recursive chmod changed \(touched.count) files outside"); break }
        }
        stop.raise()
        while !swapper.isFinished { usleep(1000) }
        #expect(permissions(of: outside) == 0o755)
    }
}

private final class StopSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var isRaised: Bool { lock.withLock { raised } }
    func raise() { lock.withLock { raised = true } }
}
