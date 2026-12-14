import Darwin
import Dispatch
import FilaProtocol
import Foundation

/// Spawns `fila-archive` with empty env and `argv == [helper]`, streaming JSON lines over pipes.
enum ArchiveHelperRun {
    static let maximumLineLength = 64 * 1024

    static func run(
        helper: String,
        task: ArchiveHelperTask,
        job: FileJob,
        report: @escaping (JobProgress) -> Void,
        note: @escaping (String) -> Void,
    ) throws -> FilaFailure {
        let request = try JSONEncoder().encode(task)

        var toChild: [Int32] = [-1, -1]
        var fromChild: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0 else { throw FilaFailure(errno: Darwin.errno, path: helper) }
        guard pipe(&fromChild) == 0 else {
            let failure = FilaFailure(errno: Darwin.errno, path: helper)
            close(toChild[0]); close(toChild[1])
            throw failure
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, toChild[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], STDOUT_FILENO)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Close inherited fds, restore SIGPIPE, and unblock signals (dispatch workers mask SIGTERM).
        var defaulted = sigset_t()
        sigemptyset(&defaulted)
        sigaddset(&defaulted, SIGPIPE)
        posix_spawnattr_setsigdefault(&attributes, &defaulted)
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        posix_spawnattr_setsigmask(&attributes, &unblocked)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(helper), nil]
        defer { argv.forEach { free($0) } }
        let envp: [UnsafeMutablePointer<CChar>?] = [nil]
        let spawned = posix_spawn(&pid, helper, &actions, &attributes, argv, envp)
        close(toChild[0])
        close(fromChild[1])
        guard spawned == 0 else {
            close(toChild[1]); close(fromChild[0])
            throw FilaFailure(errno: spawned, path: helper)
        }
        job.attachHelper(pid)

        writeFully(request, to: toChild[1])
        close(toChild[1])

        var completion: FilaFailure?
        readLines(from: fromChild[0]) { line in
            guard let decoded = try? JSONDecoder().decode(ArchiveHelperLine.self, from: line) else { return }
            switch decoded {
            case let .progress(progress): report(progress)
            case let .note(text): note(text)
            case let .completed(outcome, skipped):
                completion = outcome
                job.skippedItems = max(0, skipped)
            }
        }
        close(fromChild[0])

        // Wait without reaping, detach pid, then reap so a racing cancel cannot signal a recycled pid.
        var exited = siginfo_t()
        while waitid(P_PID, id_t(pid), &exited, WEXITED | WNOWAIT) < 0, Darwin.errno == EINTR {}
        job.detachHelper()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, Darwin.errno == EINTR {}

        if let completion { return completion }
        if job.isCancelled { return FilaFailure(code: .cancelled) }
        note("fila-archive exited with status \(status) before reporting an outcome")
        return FilaFailure(code: .operationFailed, systemError: EIO, path: helper)
    }

    private static func writeFully(_ data: Data, to descriptor: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let put = write(descriptor, base.advanced(by: sent), raw.count - sent)
                if put < 0 {
                    if Darwin.errno == EINTR { continue }
                    return
                }
                sent += put
            }
        }
    }

    static func readLines(from descriptor: Int32, _ each: (Data) -> Void) {
        var pending = Data()
        var discarding = false
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let got = read(descriptor, &buffer, buffer.count)
            if got < 0 {
                if Darwin.errno == EINTR { continue }
                break
            }
            if got == 0 { break }
            var chunk = buffer[0 ..< got]
            while let newline = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                if !discarding {
                    pending.append(contentsOf: chunk[..<newline])
                    if pending.count <= maximumLineLength { each(pending) }
                }
                pending.removeAll(keepingCapacity: true)
                discarding = false
                chunk = chunk[(newline + 1)...]
            }
            guard !discarding else { continue }
            pending.append(contentsOf: chunk)
            if pending.count > maximumLineLength {
                pending.removeAll()
                discarding = true
            }
        }
        if !discarding, !pending.isEmpty { each(pending) }
    }
}
