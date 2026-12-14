import Darwin
import Dispatch
import FilaFileOps
@testable import FilaTerminal
import FilaTestSupport
import Foundation
import Testing

@Suite("Terminal pump")
struct TerminalPTYTests {
    private var operations: FileOperations {
        _ = TerminalSessionFixture.executable
        return FileOperations(bootstrapRoot: TerminalSessionFixture.root)
    }

    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        private var ended = false

        func append(_ data: Data) { lock.lock(); defer { lock.unlock() }; text += String(decoding: data, as: UTF8.self) }
        func markEnded() { lock.lock(); defer { lock.unlock() }; ended = true }
        var contents: String { lock.lock(); defer { lock.unlock() }; return text }
        var hasEnded: Bool { lock.lock(); defer { lock.unlock() }; return ended }

        func wait(for needle: String, seconds: Double = 10) -> Bool { waitUntil(seconds: seconds) { self.contents.contains(needle) } }
        func waitForEnd(seconds: Double = 10) -> Bool { waitUntil(seconds: seconds) { self.hasEnded } }

        private func waitUntil(seconds: Double, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if condition() { return true }
                usleep(10000)
            }
            return condition()
        }
    }

    private func withPTY(_ executable: String = "/bin/sh", _ body: (TerminalPTY, TerminalProcess, Sink) throws -> Void) throws {
        let launch = try operations.openTerminal(TerminalRequest(executable: executable, columns: 80, rows: 24))
        let sink = Sink()
        let pty = TerminalPTY(descriptor: launch.descriptor)
        pty.onOutput = { sink.append($0) }
        pty.onEnd = { sink.markEnded() }
        pty.start()
        defer { pty.close(); launch.process.terminate() }
        try body(pty, launch.process, sink)
    }

    @Test
    func `bytes travel both ways between the program and the pump`() throws {
        try withPTY { pty, _, sink in
            pty.send(Data("printf 'fila-marker\\n'\n".utf8))
            #expect(sink.wait(for: "fila-marker"))
        }
    }

    @Test
    func `a resize reaches the program, which is what SIGWINCH is`() throws {
        try withPTY { pty, _, sink in
            pty.resize(columns: 132, rows: 40)
            pty.send(Data("stty size\n".utf8))
            #expect(sink.wait(for: "40 132"))
        }
    }

    @Test
    func `a paste larger than the terminal's own buffer arrives whole`() throws {
        // Lines rather than one 40 KB line so canonical-mode MAX_CANON doesn't interfere.
        try withPTY("/bin/cat") { pty, _, sink in
            let paste = String(repeating: "0123456789\n", count: 4000) + "END-OF-PASTE\n"
            pty.send(Data(paste.utf8))
            #expect(sink.wait(for: "END-OF-PASTE", seconds: 30))
        }
    }

    @Test
    func `the pump reports the program letting go of the terminal`() throws {
        try withPTY { pty, _, sink in
            pty.send(Data("exit 0\n".utf8))
            #expect(sink.waitForEnd())
        }
    }

    @Test
    func `closing the master hangs the session up`() throws {
        let launch = try operations.openTerminal(TerminalRequest(executable: "/bin/sh"))
        let pty = TerminalPTY(descriptor: launch.descriptor)
        pty.start()
        let ended = DispatchSemaphore(value: 0)
        launch.process.watch { ended.signal() }
        pty.close()
        #expect(ended.wait(timeout: .now() + 10) == .success)
    }

    @Test
    func `closing the pump lets go of what its output handler holds`() throws {
        final class Captured: Sendable {}
        var pair: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { Darwin.close(pair[1]) }
        let pty = TerminalPTY(descriptor: pair[0])
        weak var held: Captured?
        do {
            let captured = Captured()
            held = captured
            pty.onOutput = { _ in _ = captured }
        }
        pty.start()
        pty.close()
        let deadline = Date().addingTimeInterval(5)
        while held != nil, Date() < deadline { usleep(10000) }
        #expect(held == nil)
        withExtendedLifetime(pty) {}
    }
}
