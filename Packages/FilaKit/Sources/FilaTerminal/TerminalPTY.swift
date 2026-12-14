import Darwin
import Dispatch
import Foundation

public final class TerminalPTY: @unchecked Sendable {
    private static let readByteCount = 64 * 1024
    private static let pendingInputLimit = 1 << 20

    private let descriptor: Int32
    private let queue = DispatchQueue(label: "wiki.qaq.fila.pty", qos: .userInitiated)
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var liveSourceCount = 0
    private var isWriteSourceRunning = false
    private var isClosed = false
    private var hasEnded = false
    private var pending = Data()
    private var pendingOffset = 0

    public var onOutput: (@Sendable (Data) -> Void)?
    public var onEnd: (@Sendable () -> Void)?

    public init(descriptor: Int32) {
        self.descriptor = descriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK)
    }

    deinit {
        if liveSourceCount == 0, !isClosed { Darwin.close(descriptor) }
    }

    public func start() {
        queue.async { [self] in
            guard liveSourceCount == 0, !isClosed else { return }
            let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            reader.setEventHandler { self.drain() }
            reader.setCancelHandler { self.sourceFinished() }
            readSource = reader
            liveSourceCount += 1

            let writer = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
            writer.setEventHandler { self.flush() }
            writer.setCancelHandler { self.sourceFinished() }
            // Activate before suspending so cancel handlers run and releasing never traps.
            writer.activate()
            writer.suspend()
            writeSource = writer
            liveSourceCount += 1

            reader.activate()
        }
    }

    public func send(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [self] in
            guard !hasEnded, !isClosed, pending.count - pendingOffset + data.count <= Self.pendingInputLimit else { return }
            pending.append(data)
            flush()
        }
    }

    public func resize(columns: UInt16, rows: UInt16) {
        queue.async { [self] in
            guard !isClosed else { return }
            var size = winsize(ws_row: max(1, rows), ws_col: max(1, columns), ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(descriptor, TIOCSWINSZ, &size)
        }
    }

    public func close() {
        queue.async { [self] in
            guard !isClosed else { return }
            finish()
            onOutput = nil
            guard liveSourceCount > 0 else {
                isClosed = true
                Darwin.close(descriptor)
                return
            }
            if !isWriteSourceRunning {
                isWriteSourceRunning = true
                writeSource?.resume()
            }
            writeSource?.cancel()
            readSource?.cancel()
            writeSource = nil
            readSource = nil
        }
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: Self.readByteCount)
        while true {
            let got = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, Self.readByteCount) }
            if got > 0 {
                onOutput?(Data(buffer[0 ..< got]))
                if got < Self.readByteCount { return }
                continue
            }
            if got < 0, errno == EINTR { continue }
            if got < 0, errno == EAGAIN { return }
            readSource?.cancel()
            readSource = nil
            finish()
            return
        }
    }

    private func flush() {
        while pendingOffset < pending.count {
            let wrote = pending.withUnsafeBytes { write(descriptor, $0.baseAddress! + pendingOffset, $0.count - pendingOffset) }
            if wrote > 0 { pendingOffset += wrote; continue }
            if wrote < 0, errno == EINTR { continue }
            if wrote < 0, errno == EAGAIN {
                if !isWriteSourceRunning {
                    isWriteSourceRunning = true
                    writeSource?.resume()
                }
                return
            }
            break
        }
        pending.removeAll(keepingCapacity: false)
        pendingOffset = 0
        if isWriteSourceRunning {
            isWriteSourceRunning = false
            writeSource?.suspend()
        }
    }

    private func finish() {
        guard !hasEnded else { return }
        hasEnded = true
        let handler = onEnd
        onEnd = nil
        handler?()
    }

    private func sourceFinished() {
        liveSourceCount -= 1
        guard liveSourceCount == 0, !isClosed else { return }
        isClosed = true
        Darwin.close(descriptor)
    }
}
