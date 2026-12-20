import CRemoveFile
import Darwin
import Dispatch
import FilaProtocol
import Foundation

final class JobTally {
    let job: FileJob
    private(set) var failure: FilaFailure?
    var clonesInPlace = false

    private let report: (JobProgress) -> Void
    private var completedBytes: Int64 = 0
    private var currentFileBytes: Int64 = 0
    private var itemsDone: Int64 = 0
    private var currentPath = ""
    private var lastReport = DispatchTime(uptimeNanoseconds: 1)

    init(job: FileJob, report: @escaping (JobProgress) -> Void) {
        self.job = job
        self.report = report
    }

    func beginItem(_ path: String) {
        currentPath = path
        currentFileBytes = 0
        emit(throttled: true)
    }

    func fileProgress(_ bytes: Int64) {
        currentFileBytes = bytes
        emit(throttled: true)
    }

    func finishedItem() {
        completedBytes += currentFileBytes
        currentFileBytes = 0
        itemsDone += 1
        emit(throttled: true)
    }

    func flush() { emit(throttled: false) }

    func recordCopyFailure(source: String?, destination: String?) {
        guard failure == nil else { return }
        let code = Darwin.errno
        let errno = code == 0 ? EIO : code
        failure = FilaFailure(errno: errno, path: filaCopyFailurePath(errno, source: source, destination: destination))
    }

    func recordFailure(_ failure: FilaFailure) {
        if self.failure == nil { self.failure = failure }
    }

    func forgetFailure() { failure = nil }

    private func emit(throttled: Bool) {
        let now = DispatchTime.now()
        if throttled, now.uptimeNanoseconds &- lastReport.uptimeNanoseconds < 100_000_000 { return }
        lastReport = now
        report(JobProgress(
            bytesDone: completedBytes + currentFileBytes,
            bytesTotal: 0,
            itemsDone: itemsDone,
            itemsTotal: 0,
            currentPath: currentPath,
        ))
    }
}

func filaFailsWriting(_ code: Int32) -> Bool {
    code == EROFS || code == ENOSPC || code == EDQUOT
}

func filaCopyFailurePath(_ code: Int32, source: String?, destination: String?) -> String? {
    if filaFailsWriting(code) { return destination ?? source }
    if (code == EPERM || code == EACCES), let destination, let source, access(source, R_OK) == 0 {
        return destination
    }
    return source
}

let filaCopyProgress: copyfile_callback_t = { what, stage, state, source, destination, context in
    guard let context else { return COPYFILE_CONTINUE }
    let tally = Unmanaged<JobTally>.fromOpaque(context).takeUnretainedValue()
    if tally.job.isCancelled { return COPYFILE_QUIT }

    // Abort on errors so a partial copy is never reported as success.
    if stage == COPYFILE_ERR || what == COPYFILE_RECURSE_ERROR {
        tally.recordCopyFailure(
            source: source.map { String(cString: $0) },
            destination: destination.map { String(cString: $0) },
        )
        return COPYFILE_QUIT
    }

    if stage == COPYFILE_START || stage == COPYFILE_PROGRESS {
        do {
            var descriptor: Int32 = -1
            if what == COPYFILE_COPY_DATA,
               copyfile_state_get(state, UInt32(COPYFILE_STATE_DST_FD), &descriptor) == 0, descriptor >= 0
            {
                try StorageSpace.requireAvailable(descriptor: descriptor)
            } else if !tally.clonesInPlace, let destination {
                try StorageSpace.requireAvailable(at: FilaPath.directory(of: String(cString: destination)))
            }
        } catch let failure as FilaFailure {
            tally.recordFailure(failure)
            return COPYFILE_QUIT
        } catch {
            tally.recordFailure(FilaFailure(errno: EIO))
            return COPYFILE_QUIT
        }
    }

    switch (what, stage) {
    case (COPYFILE_RECURSE_FILE, COPYFILE_START), (COPYFILE_RECURSE_DIR, COPYFILE_START):
        tally.beginItem(source.map { String(cString: $0) } ?? "")
    case (COPYFILE_COPY_DATA, COPYFILE_PROGRESS), (COPYFILE_COPY_DATA, COPYFILE_FINISH):
        var copied: off_t = 0
        if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
            tally.fileProgress(Int64(copied))
        }
    case (COPYFILE_RECURSE_FILE, COPYFILE_FINISH), (COPYFILE_RECURSE_DIR, COPYFILE_FINISH):
        if what == COPYFILE_RECURSE_FILE, let source, let destination {
            do {
                try filaRestoreSetID(state: state, source: String(cString: source), clone: String(cString: destination))
            } catch let failure as FilaFailure {
                tally.recordFailure(failure)
                return COPYFILE_QUIT
            } catch {
                tally.recordFailure(FilaFailure(errno: EIO))
                return COPYFILE_QUIT
            }
        }
        tally.finishedItem()
    default:
        break
    }
    return COPYFILE_CONTINUE
}

private func filaRestoreSetID(state: copyfile_state_t?, source: String, clone: String) throws {
    var wasCloned = false
    guard copyfile_state_get(state, UInt32(COPYFILE_STATE_WAS_CLONED), &wasCloned) == 0, wasCloned else { return }
    var original = stat()
    guard lstat(source, &original) == 0 else { return }
    try filaWithDirectory(FilaPath.directory(of: clone)) { directory in
        try filaRestoreSetID(of: FilaPath.name(of: clone), in: directory, path: clone, source: original)
    }
}

/// Restores setuid/setgid cleared by `clonefile(2)` only if the cloned file still matches its source.
func filaRestoreSetID(of name: String, in directory: Int32, path: String, source: stat) throws {
    let setID = mode_t(S_ISUID | S_ISGID)
    guard source.st_mode & S_IFMT == S_IFREG, source.st_mode & setID != 0 else { return }
    var copied = stat()
    try filaCheck(path) { fstatat(directory, name, &copied, AT_SYMLINK_NOFOLLOW) }
    guard copied.st_mode & S_IFMT == S_IFREG, copied.st_nlink == 1,
          copied.st_uid == source.st_uid, copied.st_gid == source.st_gid,
          copied.st_size == source.st_size,
          copied.st_mtimespec.tv_sec == source.st_mtimespec.tv_sec,
          copied.st_mtimespec.tv_nsec == source.st_mtimespec.tv_nsec,
          copied.st_mode & 0o1777 == source.st_mode & 0o1777,
          copied.st_mode & setID != source.st_mode & setID
    else { return }
    let immovable = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
    let flags = copied.st_flags
    if flags & immovable != 0 {
        do {
            try filaSetFlags(flags & ~immovable, of: name, in: directory, path: path)
        } catch let failure as FilaFailure where failure.systemError == EPERM {
            return
        }
    }
    try filaCheck(path) {
        fchmodat(directory, name, (copied.st_mode & 0o7777) | (source.st_mode & setID), AT_SYMLINK_NOFOLLOW)
    }
    if flags & immovable != 0 {
        try filaSetFlags(flags, of: name, in: directory, path: path)
    }
}

let filaRemoveProgress: removefile_callback_t = { _, path, context in
    guard let context else { return Int32(REMOVEFILE_PROCEED) }
    let tally = Unmanaged<JobTally>.fromOpaque(context).takeUnretainedValue()
    if tally.job.isCancelled { return Int32(REMOVEFILE_STOP) }
    tally.beginItem(path.map { String(cString: $0) } ?? "")
    tally.finishedItem()
    return Int32(REMOVEFILE_PROCEED)
}
