import Darwin
import FilaFileOps
import FilaProtocol
import Foundation
import Testing

@Suite("DaemonJobStore")
struct DaemonJobStoreTests {
    @Test("Records completed snapshots atomically, deduplicates by taskID, and enforces cap")
    func recordAndCap() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fila-job-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("jobs.json")
        let store = DaemonJobStore(url: file, limit: 3)
        #expect(store.load().isEmpty)

        let firstID = UUID()
        let first = JobSnapshot(
            identifier: 1,
            taskID: firstID,
            kind: .copy,
            sources: ["/src/1"],
            destination: "/dst",
            status: .completed(FilaFailure(code: .success), skipped: 0),
        )
        store.record(first)
        #expect(store.load() == [first])

        var status = stat()
        #expect(stat(file.path, &status) == 0)
        #expect(status.st_mode & 0o777 == 0o600)

        let updatedFirst = JobSnapshot(
            identifier: 1,
            taskID: firstID,
            kind: .copy,
            sources: ["/src/1"],
            destination: "/dst",
            status: .completed(FilaFailure(code: .cancelled), skipped: 0),
        )
        store.record(updatedFirst)
        #expect(store.load() == [updatedFirst])

        for index in 2 ... 4 {
            store.record(JobSnapshot(
                identifier: UInt64(index),
                taskID: UUID(),
                kind: .compress,
                sources: ["/src/\(index)"],
                destination: "/dst/\(index).zip",
                status: .completed(FilaFailure(code: .success), skipped: 0),
            ))
        }
        let loaded = store.load()
        #expect(loaded.count == 3)
        #expect(loaded.map(\.identifier) == [2, 3, 4])
    }

    @Test("Corrupt store file returns empty array safely")
    func corruptFileReturnsEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fila-job-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("jobs.json")
        try Data("not json".utf8).write(to: file)
        let store = DaemonJobStore(url: file)
        #expect(store.load().isEmpty)
    }
}
