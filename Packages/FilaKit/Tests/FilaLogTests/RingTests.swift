@testable import FilaLog
import Foundation
import Testing

private let smallCapacity = FilaLogRing.headerByteCount + FilaLogRing.maximumMessageByteCount + 256

@Suite("Log ring")
struct RingTests {
    @Test
    func `Reads back what was written`() {
        var ring = FilaLogRing(capacityBytes: 64 * 1024)
        ring.append(level: .warning, source: .daemon, message: "guard refused /private/var")
        ring.append(level: .error, source: .app, message: "open failed errno 1")

        let records = ring.records(since: 0)
        #expect(records.count == 2 && ring.droppedCount == 0 && records[0].time <= records[1].time)
        #expect(records[0].sequence == 1 && records[0].level == .warning && records[0].source == .daemon && records[0].message == "guard refused /private/var")
        #expect(records[1].sequence == 2 && records[1].level == .error && records[1].source == .app && records[1].message == "open failed errno 1")
    }

    @Test
    func `A cursor returns only what came after it`() {
        var ring = FilaLogRing(capacityBytes: 64 * 1024)
        for index in 1 ... 10 { ring.append(level: .info, source: .app, message: "line \(index)") }
        #expect(ring.records(since: 0).count == 10 && ring.records(since: 7).map(\.message) == ["line 8", "line 9", "line 10"])
        #expect(ring.records(since: 10).isEmpty && ring.records(since: 999).isEmpty)
    }

    @Test
    func `Never exceeds its capacity, however much is logged`() {
        var ring = FilaLogRing(capacityBytes: smallCapacity)
        for index in 1 ... 5000 { ring.append(level: .verbose, source: .daemon, message: "list /private/var/mobile entry \(index)") }
        let records = ring.records(since: 0)
        #expect(!records.isEmpty && ring.usedBytes <= ring.capacityBytes && ring.capacityBytes == smallCapacity && ring.droppedCount == UInt64(5000 - records.count))
    }

    @Test
    func `Evicts oldest first and keeps the newest intact across the wrap`() {
        var ring = FilaLogRing(capacityBytes: smallCapacity)
        for index in 1 ... 400 { ring.append(level: .info, source: .app, message: String(repeating: "x", count: index % 37) + "|\(index)") }
        let records = ring.records(since: 0)
        #expect(records.last?.sequence == 400 && records.last?.message.hasSuffix("|400") == true)
        for (offset, record) in records.enumerated() {
            #expect(record.sequence == records[0].sequence + UInt64(offset) && record.message.hasSuffix("|\(record.sequence)"))
        }
    }

    @Test
    func `Truncates an over-long message rather than growing for it`() {
        var ring = FilaLogRing(capacityBytes: 64 * 1024)
        ring.append(level: .info, source: .app, message: String(repeating: "p", count: 10000))
        #expect(ring.records(since: 0)[0].message.utf8.count == FilaLogRing.maximumMessageByteCount)
    }

    @Test
    func `A cut multi-byte scalar decodes rather than throwing the line away`() {
        for padding in 0 ... 3 {
            var ring = FilaLogRing(capacityBytes: 64 * 1024)
            let prefix = String(repeating: "a", count: FilaLogRing.maximumMessageByteCount - padding)
            ring.append(level: .info, source: .app, message: prefix + String(repeating: "文", count: 4))
            #expect(ring.usedBytes == FilaLogRing.headerByteCount + FilaLogRing.maximumMessageByteCount)
            #expect(ring.records(since: 0)[0].message.hasPrefix(prefix))
        }
    }

    @Test
    func `Clearing keeps the sequence, so a poller is never handed a number twice`() {
        var ring = FilaLogRing(capacityBytes: 64 * 1024)
        for index in 1 ... 5 { ring.append(level: .info, source: .app, message: "\(index)") }
        ring.removeAll()
        #expect(ring.records(since: 0).isEmpty)
        ring.append(level: .info, source: .app, message: "after")
        #expect(ring.records(since: 0).map(\.sequence) == [6])
    }

    @Test
    func `A capacity too small for one frame is raised to fit one`() {
        var ring = FilaLogRing(capacityBytes: 8)
        #expect(ring.capacityBytes >= FilaLogRing.headerByteCount + FilaLogRing.maximumMessageByteCount)
        ring.append(level: .info, source: .app, message: "still recorded")
        #expect(ring.records(since: 0).map(\.message) == ["still recorded"])
    }
}

@Suite("Log levels and writing", .serialized)
struct FilaLogTests {
    @Test
    func `Order runs verbose → error, and the threshold filters from below`() {
        #expect(FilaLog.Level.verbose < .info && FilaLog.Level.info < .warning && FilaLog.Level.warning < .error)
        #expect(FilaLog.Level.allCases.count == 4 && FilaLog.Level.allCases.map(\.rawValue) == [0, 1, 2, 3])
    }

    @Test
    func `Verbose is off by default and switches at runtime`() {
        let original = FilaLog.minimumLevel
        defer { FilaLog.minimumLevel = original }
        FilaLog.minimumLevel = .info
        #expect(!FilaLog.isEnabled(.verbose) && FilaLog.isEnabled(.info) && FilaLog.isEnabled(.error))
        FilaLog.minimumLevel = .verbose
        #expect(FilaLog.isEnabled(.verbose))
        FilaLog.minimumLevel = .error
        #expect(!FilaLog.isEnabled(.warning) && FilaLog.isEnabled(.error))
    }

    @Test
    func `A message below the threshold is never even built`() {
        let original = FilaLog.minimumLevel
        defer { FilaLog.minimumLevel = original }
        FilaLog.minimumLevel = .warning
        final class Counter: @unchecked Sendable { var value = 0 }
        let counter = Counter()
        FilaLog.verbose({ counter.value += 1; return "built" }())
        #expect(counter.value == 0)
        FilaLog.warning({ counter.value += 1; return "built" }())
        #expect(counter.value == 1)
    }

    @Test
    func `Lines land in the shared ring and come back through the cursor`() {
        let original = FilaLog.minimumLevel
        defer { FilaLog.minimumLevel = original }
        FilaLog.start(.app, capacityBytes: 64 * 1024); FilaLog.clear(); FilaLog.minimumLevel = .verbose
        FilaLog.info("hello \(1)"); FilaLog.error("open /private/var errno 13")
        let mine: ([FilaLog.Record]) -> [FilaLog.Record] = { $0.filter { $0.message == "hello 1" || $0.message == "open /private/var errno 13" } }
        let records = mine(FilaLog.snapshot().records)
        #expect(records.count == 2 && records[0].message == "hello 1" && records[0].source == .app && records[1].level == .error)
        #expect(mine(FilaLog.snapshot(since: records[0].sequence).records).map(\.message) == ["open /private/var errno 13"])
    }

    @Test
    func `A credential is scrubbed on the way in, so no copy is kept anywhere`() {
        let original = FilaLog.minimumLevel
        defer { FilaLog.minimumLevel = original }
        FilaLog.start(.daemon, capacityBytes: 64 * 1024); FilaLog.clear(); FilaLog.minimumLevel = .verbose
        FilaLog.info("PROPFIND https://bob:hunter2@dav.example.com/share")
        FilaLog.info("Authorization: Basic Ym9iOmh1bnRlcjI=")
        let messages = FilaLog.snapshot().records.map(\.message).filter { $0.hasPrefix("PROPFIND ") || $0.hasPrefix("Authorization: ") }
        #expect(messages.count == 2 && !messages.contains { $0.contains("hunter2") || $0.contains("Ym9iOmh1bnRlcjI=") })
        #expect(messages[0].contains("bob") && messages[0].contains("dav.example.com"))
    }

    @Test
    func `Concurrent writers neither lose a line nor corrupt one`() {
        let original = FilaLog.minimumLevel
        defer { FilaLog.minimumLevel = original }
        FilaLog.start(.daemon, capacityBytes: 1 << 20); FilaLog.clear(); FilaLog.minimumLevel = .verbose
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for index in 0 ..< 250 { FilaLog.verbose("worker \(worker) line \(index)") }
        }
        let (all, dropped) = FilaLog.snapshot()
        let records = all.filter { $0.message.hasPrefix("worker ") }
        #expect(dropped == 0 && records.count == 2000 && Set(records.map(\.sequence)).count == 2000 && Set(records.map(\.message)).count == 2000)
    }
}
