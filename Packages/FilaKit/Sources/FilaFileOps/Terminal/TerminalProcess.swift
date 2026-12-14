import Darwin
import Dispatch
import FilaProtocol

public final class TerminalProcess: @unchecked Sendable {
    public let processIdentifier: pid_t

    private let queue = DispatchQueue(label: "wiki.qaq.fila.terminal", qos: .utility)
    private var exitSource: DispatchSourceProcess?
    private var killTimer: DispatchSourceTimer?
    private var hasExited = false
    private var onExit: (@Sendable () -> Void)?

    init(processIdentifier: pid_t) { self.processIdentifier = processIdentifier }

    public func watch(onExit: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard exitSource == nil, !hasExited else { return }
            self.onExit = onExit
            let source = DispatchSource.makeProcessSource(identifier: processIdentifier, eventMask: .exit, queue: queue)
            // Keep zombie waitable until group kill finishes so PID cannot be recycled under delayed killpg.
            source.setEventHandler { self.beginTermination() }
            exitSource = source
            source.activate()

            var information = siginfo_t()
            var result: Int32
            repeat {
                result = waitid(P_PID, id_t(processIdentifier), &information, WEXITED | WNOHANG | WNOWAIT)
            } while result < 0 && Darwin.errno == EINTR
            if result == 0, information.si_pid == processIdentifier {
                beginTermination()
            } else if result < 0, Darwin.errno == ECHILD {
                settle()
            }
        }
    }

    public func terminate() {
        queue.async { [self] in beginTermination() }
    }

    private func beginTermination() {
        guard !hasExited, killTimer == nil else { return }
        _ = killpg(processIdentifier, SIGHUP)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + FilaProtocol.terminalHangupGraceSeconds, repeating: .milliseconds(100))
        timer.setEventHandler {
            guard !self.hasExited else { return }
            _ = killpg(self.processIdentifier, SIGKILL)
            self.reapIfExited()
        }
        killTimer = timer
        timer.activate()
    }

    private func reapIfExited() {
        guard !hasExited else { return }
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(processIdentifier, &status, WNOHANG)
        } while result < 0 && Darwin.errno == EINTR
        guard result == processIdentifier || (result < 0 && Darwin.errno == ECHILD) else { return }
        settle()
    }

    private func settle() {
        guard !hasExited else { return }
        hasExited = true
        exitSource?.cancel()
        exitSource = nil
        killTimer?.cancel()
        killTimer = nil
        let handler = onExit
        onExit = nil
        handler?()
    }
}
