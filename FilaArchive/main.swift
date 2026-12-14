import Darwin
import Dispatch
import FilaFileOps
import FilaFormats
import FilaProtocol
import Foundation

let output = FileHandle.standardOutput
let encoder = JSONEncoder()

func emit(_ line: ArchiveHelperLine) {
    guard var data = try? encoder.encode(line) else { return }
    data.append(UInt8(ascii: "\n"))
    output.write(data)
}

final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    private var job: ArchiveJob?

    func request() {
        lock.lock()
        requested = true
        let current = job
        lock.unlock()
        current?.cancel()
    }

    func attach(_ job: ArchiveJob) {
        lock.lock()
        self.job = job
        let shouldCancel = requested
        lock.unlock()
        if shouldCancel { job.cancel() }
    }
}

// Block SIGTERM before registering the source so an early cancel stays pending instead of killing the process.
let cancellation = Cancellation()
var terminate = sigset_t()
sigemptyset(&terminate)
sigaddset(&terminate, SIGTERM)
pthread_sigmask(SIG_BLOCK, &terminate, nil)
let registered = DispatchSemaphore(value: 0)
let stop = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
stop.setRegistrationHandler { registered.signal() }
stop.setEventHandler { cancellation.request() }
stop.activate()
registered.wait()
var pending = sigset_t()
if sigpending(&pending) == 0, sigismember(&pending, SIGTERM) == 1 { cancellation.request() }
signal(SIGTERM, SIG_IGN)
pthread_sigmask(SIG_UNBLOCK, &terminate, nil)

guard let task = try? JSONDecoder().decode(ArchiveHelperTask.self, from: FileHandle.standardInput.readDataToEndOfFile()) else {
    emit(.completed(FilaFailure(code: .invalidRequest, systemError: EINVAL), skipped: 0))
    exit(EX_DATAERR)
}

let job = ArchiveJob(request: task.request, operations: FileOperations(bootstrapRoot: task.bootstrapRoot))
cancellation.attach(job)
let outcome = job.run(report: { emit(.progress($0)) }, note: { emit(.note($0)) })
emit(.completed(outcome, skipped: job.skippedItems))
exit(outcome.code == .success ? EXIT_SUCCESS : EXIT_FAILURE)
