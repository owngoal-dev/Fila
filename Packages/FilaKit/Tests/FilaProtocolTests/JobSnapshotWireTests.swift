import FilaProtocol
import Foundation
import Testing
import XPC

@Suite("JobSnapshot Wire")
struct JobSnapshotWireTests {
    @Test("JobRequest preserves taskID across XPC round-trip")
    func requestTaskIDRoundTrip() {
        let taskID = UUID()
        let original = JobRequest(
            kind: .copy,
            sources: ["/tmp/a", "/tmp/b"],
            destination: "/tmp/dst",
            taskID: taskID,
            overwrite: true,
        )
        let message = xpc_dictionary_create(nil, nil, 0)
        original.encode(into: message)
        let decoded = JobRequest(decoding: message)
        #expect(decoded == original)
        #expect(decoded?.taskID == taskID)
    }

    @Test("JobSnapshot round-trips running with and without progress and completed with failure")
    func snapshotRoundTrips() {
        let runningNil = JobSnapshot(
            identifier: 7,
            taskID: UUID(),
            kind: .compress,
            sources: ["/a/one", "/a/two"],
            destination: "/a/out.zip",
            status: .running(nil),
        )
        #expect(JobSnapshot(decoding: runningNil.encoded()) == runningNil)

        let runningProgress = JobSnapshot(
            identifier: 8,
            taskID: UUID(),
            kind: .extract,
            sources: ["/a/out.zip"],
            destination: "/a/dir",
            status: .running(JobProgress(bytesDone: 512, bytesTotal: 2048, itemsDone: 3, itemsTotal: 10, currentPath: "/a/dir/file.txt")),
        )
        #expect(JobSnapshot(decoding: runningProgress.encoded()) == runningProgress)

        let completed = JobSnapshot(
            identifier: 9,
            taskID: UUID(),
            kind: .move,
            sources: ["/a/src"],
            destination: "/b/dst",
            status: .completed(FilaFailure(code: .operationFailed, systemError: ENOSPC, path: "/b/dst", reason: .conflictingNames), skipped: 4),
        )
        #expect(JobSnapshot(decoding: completed.encoded()) == completed)
    }

    @Test("Only copy, move, compress, and extract persist across daemon disconnect")
    func persistsAcrossDisconnectClassification() {
        #expect(FilaJobKind.copy.persistsAcrossDisconnect)
        #expect(FilaJobKind.move.persistsAcrossDisconnect)
        #expect(FilaJobKind.compress.persistsAcrossDisconnect)
        #expect(FilaJobKind.extract.persistsAcrossDisconnect)
        #expect(!FilaJobKind.search.persistsAcrossDisconnect)
        #expect(!FilaJobKind.delete.persistsAcrossDisconnect)
        #expect(!FilaJobKind.restore.persistsAcrossDisconnect)
    }
}
