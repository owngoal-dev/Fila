import Darwin
import Foundation

#if canImport(os)
    import os
#endif

public enum FilaLog {
    public enum Source: UInt8, Sendable, Hashable {
        case app = 0
        case daemon = 1

        public var name: String {
            switch self {
            case .app: "Fila"
            case .daemon: "filad"
            }
        }
    }

    public enum Level: UInt8, Sendable, Hashable, Comparable, CaseIterable {
        case verbose = 0
        case info = 1
        case warning = 2
        case error = 3

        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        public var tag: String {
            switch self {
            case .verbose: "VERB"
            case .info: "INFO"
            case .warning: "WARN"
            case .error: "FAIL"
            }
        }
    }

    public struct Record: Sendable, Hashable {
        public var sequence: UInt64
        public var time: Double
        public var level: Level
        public var source: Source
        public var message: String

        public init(sequence: UInt64, time: Double, level: Level, source: Source, message: String) {
            self.sequence = sequence
            self.time = time
            self.level = level
            self.source = source
            self.message = message
        }
    }

    public static let daemonCapacityBytes = 128 * 1024
    public static let appCapacityBytes = 512 * 1024
    public static let instance = UUID().uuidString

    private static let state = State()

    public static func start(_ source: Source, capacityBytes: Int? = nil) {
        state.start(source, capacityBytes: capacityBytes ?? (source == .daemon ? daemonCapacityBytes : appCapacityBytes))
    }

    public static var minimumLevel: Level {
        get { state.minimumLevel }
        set { state.minimumLevel = newValue }
    }

    public static func isEnabled(_ level: Level) -> Bool { level >= state.minimumLevel }
    public static func verbose(_ message: @autoclosure () -> String) { write(.verbose, message) }
    public static func info(_ message: @autoclosure () -> String) { write(.info, message) }
    public static func warning(_ message: @autoclosure () -> String) { write(.warning, message) }
    public static func error(_ message: @autoclosure () -> String) { write(.error, message) }
    public static func log(_ level: Level, _ message: @autoclosure () -> String) { write(level, message) }
    public static func snapshot(since sequence: UInt64 = 0) -> (records: [Record], dropped: UInt64) { state.snapshot(since: sequence) }
    public static func clear() { state.clear() }

    private static func write(_ level: Level, _ message: () -> String) {
        guard isEnabled(level) else { return }
        state.append(level, message())
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var ring = FilaLogRing(capacityBytes: FilaLog.daemonCapacityBytes)
        private var source = Source.app
        private var level = Level.info

        #if canImport(os)
            private var logger = Logger(subsystem: "wiki.qaq.fila", category: "app")
        #endif

        var minimumLevel: Level {
            get { lock.lock(); defer { lock.unlock() }; return level }
            set { lock.lock(); level = newValue; lock.unlock() }
        }

        func start(_ source: Source, capacityBytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            self.source = source
            if capacityBytes != ring.capacityBytes {
                ring = FilaLogRing(capacityBytes: capacityBytes)
            }
            #if canImport(os)
                logger = Logger(subsystem: "wiki.qaq.fila", category: source == .daemon ? "daemon" : "app")
            #endif
        }

        func append(_ level: Level, _ rawMessage: String) {
            let message = FilaLog.redacting(rawMessage)
            lock.lock()
            #if canImport(os)
                let logger = logger
            #endif
            ring.append(level: level, source: source, message: message)
            lock.unlock()

            #if canImport(os)
                // Redacted above and never carries file contents or credentials.
                logger.log(level: level.osLogType, "\(message, privacy: .public)")
            #endif
        }

        func snapshot(since sequence: UInt64) -> (records: [Record], dropped: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            return (ring.records(since: sequence), ring.droppedCount)
        }

        func clear() {
            lock.lock()
            ring.removeAll()
            lock.unlock()
        }
    }
}

#if canImport(os)
    private extension FilaLog.Level {
        var osLogType: OSLogType {
            switch self {
            case .verbose: .debug
            case .info: .info
            case .warning: .default
            case .error: .error
            }
        }
    }
#endif

/// Fixed-size byte ring so `filad` stays within launchd's 6 MB jetsam cap.
public struct FilaLogRing {
    public static let maximumMessageByteCount = 1024
    static let headerByteCount = 4 + 8 + 8 + 1 + 1

    public let capacityBytes: Int
    private var storage: [UInt8]
    private var start = 0
    private var used = 0
    private var sequence: UInt64 = 0
    public private(set) var droppedCount: UInt64 = 0

    public init(capacityBytes: Int) {
        self.capacityBytes = max(capacityBytes, Self.headerByteCount + Self.maximumMessageByteCount)
        storage = [UInt8](repeating: 0, count: self.capacityBytes)
    }

    public var usedBytes: Int { used }

    public mutating func append(level: FilaLog.Level, source: FilaLog.Source, message: String) {
        var payload = Array(message.utf8)
        if payload.count > Self.maximumMessageByteCount {
            payload = Array(payload[0 ..< Self.maximumMessageByteCount])
        }

        let frameSize = Self.headerByteCount + payload.count
        while used > 0, used + frameSize > capacityBytes {
            evictOldest()
        }
        guard used + frameSize <= capacityBytes else { return }

        sequence &+= 1
        write(UInt32(payload.count))
        write(sequence)
        write(FilaLogRing.now().bitPattern)
        write(byte: level.rawValue)
        write(byte: source.rawValue)
        for byte in payload { write(byte: byte) }
    }

    public func records(since sequence: UInt64) -> [FilaLog.Record] {
        var records: [FilaLog.Record] = []
        var offset = 0
        while offset < used {
            let length = Int(read(UInt32.self, at: offset))
            let recordSequence = read(UInt64.self, at: offset + 4)
            if recordSequence > sequence {
                var bytes = [UInt8](repeating: 0, count: length)
                for index in 0 ..< length {
                    bytes[index] = byte(at: offset + Self.headerByteCount + index)
                }
                records.append(FilaLog.Record(
                    sequence: recordSequence,
                    time: Double(bitPattern: read(UInt64.self, at: offset + 12)),
                    level: FilaLog.Level(rawValue: byte(at: offset + 20)) ?? .info,
                    source: FilaLog.Source(rawValue: byte(at: offset + 21)) ?? .app,
                    message: String(decoding: bytes, as: UTF8.self),
                ))
            }
            offset += Self.headerByteCount + length
        }
        return records
    }

    public mutating func removeAll() {
        start = 0
        used = 0
    }

    private mutating func evictOldest() {
        guard used > 0 else { return }
        let frameSize = Self.headerByteCount + Int(read(UInt32.self, at: 0))
        start = (start + frameSize) % capacityBytes
        used -= frameSize
        droppedCount &+= 1
    }

    private func byte(at offset: Int) -> UInt8 {
        storage[(start + offset) % capacityBytes]
    }

    private func read<T: UnsignedInteger & FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
        var value: T = 0
        for index in 0 ..< MemoryLayout<T>.size {
            value |= T(byte(at: offset + index)) << (8 * index)
        }
        return value
    }

    private mutating func write(byte: UInt8) {
        storage[(start + used) % capacityBytes] = byte
        used += 1
    }

    private mutating func write<T: UnsignedInteger & FixedWidthInteger>(_ value: T) {
        for index in 0 ..< MemoryLayout<T>.size {
            write(byte: UInt8(truncatingIfNeeded: value >> (8 * index)))
        }
    }

    static func now() -> Double {
        var value = timeval()
        gettimeofday(&value, nil)
        return Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000
    }
}
