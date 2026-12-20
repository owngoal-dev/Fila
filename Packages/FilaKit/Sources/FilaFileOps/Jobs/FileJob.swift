import CRemoveFile
import Darwin
import FilaProtocol
import Foundation

public final class FileJob: @unchecked Sendable {
    private let request: JobRequest
    private let operations: FileOperations
    private let cancellation = NSLock()
    private var cancelled = false
    private var helper: pid_t = 0

    public internal(set) var skippedItems: Int64 = 0

    public init(request: JobRequest, operations: FileOperations) {
        self.request = request
        self.operations = operations
    }

    public func cancel() {
        // Signal under the same lock `detachHelper` takes before reaping so it cannot hit a recycled pid.
        cancellation.lock()
        cancelled = true
        let pid = helper
        if pid > 0 { kill(pid, SIGTERM) }
        cancellation.unlock()
        guard pid > 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.killHelper(pid)
        }
    }

    func attachHelper(_ pid: pid_t) {
        cancellation.lock()
        helper = pid
        let stop = cancelled
        cancellation.unlock()
        if stop { cancel() }
    }

    func detachHelper() {
        cancellation.lock()
        helper = 0
        cancellation.unlock()
    }

    private func killHelper(_ pid: pid_t) {
        cancellation.lock()
        if helper == pid { kill(pid, SIGKILL) }
        cancellation.unlock()
    }

    public var isCancelled: Bool {
        cancellation.lock()
        defer { cancellation.unlock() }
        return cancelled
    }

    public func run(
        report: @escaping (JobProgress) -> Void,
        matches: @escaping (SearchBatch) -> Void = { _ in },
        note: @escaping (String) -> Void = { _ in },
    ) -> FilaFailure {
        let tally = JobTally(job: self, report: report)
        do {
            if request.kind.isArchive { return try archive(report: report, note: note) }
            try perform(tally: tally, matches: matches)
            tally.flush()
            return FilaFailure(code: .success)
        } catch let failure as FilaFailure {
            return failure
        } catch {
            return FilaFailure(code: .operationFailed)
        }
    }

    // MARK: - The work

    private func archive(report: @escaping (JobProgress) -> Void, note: @escaping (String) -> Void) throws -> FilaFailure {
        guard let helper = operations.archiveHelper else { throw FilaFailure(code: .invalidRequest, systemError: ENOSYS) }
        guard request.archive != nil, request.destination != nil, !request.sources.isEmpty else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL)
        }
        for source in request.sources { _ = try FilaPath.canonical(source) }
        return try ArchiveHelperRun.run(
            helper: helper,
            task: ArchiveHelperTask(request: request, bootstrapRoot: operations.bootstrapRoot),
            job: self,
            report: report,
            note: note,
        )
    }

    private func perform(tally: JobTally, matches: @escaping (SearchBatch) -> Void) throws {
        // Resolve and guard every source before mutating anything.
        let sources = try request.sources.map { source -> String in
            switch request.kind {
            case .move, .delete, .restore:
                try operations.resolveForDestruction(source, overrideGuard: request.overrideGuard)
            case .copy, .search:
                try FilaPath.canonical(source)
            case .compress, .extract:
                preconditionFailure("archive jobs run in the helper")
            }
        }
        if request.kind == .search {
            return try search(sources, tally: tally, deliver: matches)
        }

        let sourceSet = Set(sources)
        guard sourceSet.count == sources.count else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, reason: .overlappingSources)
        }
        for source in sources {
            var parent = FilaPath.directory(of: source)
            while parent != source {
                guard !sourceSet.contains(parent) else {
                    throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: source, reason: .overlappingSources)
                }
                if parent == "/" { break }
                parent = FilaPath.directory(of: parent)
            }
        }

        var targets: [String] = []
        if request.kind == .restore {
            targets = try sources.map { try restoreTarget(for: $0) }
            guard Set(targets).count == targets.count else {
                throw FilaFailure(code: .invalidRequest, systemError: EINVAL, reason: .conflictingNames)
            }
        } else if request.kind != .delete {
            let directory = try destinationDirectory()
            targets = try sources.map { try target(in: directory, for: $0) }
            guard Set(targets).count == targets.count else {
                throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: directory, reason: .conflictingNames)
            }
        }

        for (index, source) in sources.enumerated() {
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            tally.beginItem(source)
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            switch request.kind {
            case .copy: try copy(source, to: targets[index], overwrite: request.overwrite, tally: tally)
            case .move: try move(source, to: targets[index], overwrite: request.overwrite, tally: tally)
            case .restore:
                try move(source, to: targets[index], overwrite: false, tally: tally)
                clearTrashRecord(at: targets[index])
            case .delete: try delete(source, tally: tally)
            case .search, .compress, .extract: break
            }
        }
    }

    private func search(_ roots: [String], tally: JobTally, deliver: @escaping (SearchBatch) -> Void) throws {
        guard let query = request.query, !query.text.isEmpty else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL)
        }
        let search = TreeSearch(query: query, job: self, tally: tally, deliver: deliver)
        defer { search.flush() }
        for root in roots {
            if isCancelled { throw FilaFailure(code: .cancelled, path: root) }
            try search.run(root: root)
        }
    }

    private func destinationDirectory() throws -> String {
        guard let destination = request.destination else { throw FilaFailure(code: .invalidRequest) }
        let directory = try operations.resolveForWrite(FilaPath.resolve(FilaPath.canonical(destination)))
        var metadata = stat()
        try filaCheck(directory) { lstat(directory, &metadata) }
        guard metadata.st_mode & S_IFMT == S_IFDIR else {
            throw FilaFailure(code: .operationFailed, systemError: ENOTDIR, path: directory)
        }
        return directory
    }

    private func target(in directory: String, for source: String) throws -> String {
        guard source != directory, !FilaGuard.isAncestor(source, of: directory) else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: directory, reason: .insideSource)
        }

        let target = try operations.resolveForWrite(FilaPath.join(directory, FilaPath.name(of: source)))
        var sourceMetadata = stat()
        try filaCheck(source) { lstat(source, &sourceMetadata) }
        var targetMetadata = stat()
        guard lstat(target, &targetMetadata) == 0 else {
            guard Darwin.errno == ENOENT else { throw FilaFailure(errno: Darwin.errno, path: target) }
            return target
        }
        guard sourceMetadata.st_dev != targetMetadata.st_dev || sourceMetadata.st_ino != targetMetadata.st_ino else {
            throw FilaFailure(
                code: .invalidRequest,
                systemError: EINVAL,
                path: target,
                reason: source == target ? .sameLocation : .sameItem,
            )
        }
        // Check destruction guard before item-kind mismatch when overwrite is requested.
        if request.overwrite {
            _ = try operations.resolveForDestruction(target, overrideGuard: request.overrideGuard)
        }
        guard (sourceMetadata.st_mode & S_IFMT == S_IFDIR) == (targetMetadata.st_mode & S_IFMT == S_IFDIR) else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: target, reason: .differentItemKinds)
        }
        guard request.overwrite else { throw FilaFailure(code: .operationFailed, systemError: EEXIST, path: target) }
        if targetMetadata.st_mode & S_IFMT == S_IFDIR {
            guard let entries = opendir(target) else { throw FilaFailure(errno: Darwin.errno, path: target) }
            defer { closedir(entries) }
            Darwin.errno = 0
            while let entry = readdir(entries) {
                let name = filaText(entry.pointee.d_name)
                guard name == "." || name == ".." else {
                    throw FilaFailure(code: .operationFailed, systemError: ENOTEMPTY, path: target)
                }
            }
            guard Darwin.errno == 0 else { throw FilaFailure(errno: Darwin.errno, path: target) }
        }
        return target
    }

    private func copy(
        _ source: String,
        to target: String,
        overwrite: Bool,
        tally: JobTally,
        prepare: (String) throws -> Void = { _ in },
    ) throws {
        let (directory, targetName) = filaSplit(target)
        let temporaryName = ".fila-copy-\(UUID().uuidString)"
        let temporary = try operations.resolveForWrite(FilaPath.join(directory, temporaryName))
        let into = try filaOpenDirectory(directory)
        defer { close(into) }
        do {
            // Whole-folder clonefile drops inner ACLs and setuid bits, so folders use per-item copyfile(COPYFILE_CLONE).
            func cloneWhole() -> Bool {
                if clonefileat(AT_FDCWD, source, into, temporaryName, UInt32(CLONE_NOFOLLOW | CLONE_ACL)) == 0 { return true }
                return Darwin.errno == EINVAL
                    && clonefileat(AT_FDCWD, source, into, temporaryName, UInt32(CLONE_NOFOLLOW)) == 0
            }
            var sourceMetadata = stat()
            let sourceKnown = lstat(source, &sourceMetadata) == 0
            let isFolder = sourceKnown && sourceMetadata.st_mode & S_IFMT == S_IFDIR
            var cloned = !isFolder && cloneWhole()
            if cloned, sourceKnown {
                try filaRestoreSetID(of: temporaryName, in: into, path: temporary, source: sourceMetadata)
            }
            if !cloned {
                do {
                    try copyTree(source, to: temporary, tally: tally)
                } catch let failure as FilaFailure where isFolder && failure.systemError == ENOTSUP {
                    // Fallback for folders holding pipes/sockets/devices that copyfile cannot copy.
                    if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
                    try operations.discardTemporary(temporary)
                    cloned = cloneWhole()
                    guard cloned else { throw failure }
                    tally.forgetFailure()
                }
            }
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            var metadata = stat()
            try filaCheck(temporary) { fstatat(into, temporaryName, &metadata, AT_SYMLINK_NOFOLLOW) }
            let immovable = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
            if metadata.st_flags & immovable != 0 {
                try operations.requireUnshared(metadata, path: temporary)
                try filaSetFlags(metadata.st_flags & ~immovable, of: temporaryName, in: into, path: temporary)
            }
            try prepare(temporary)
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            try filaCheck(target) {
                renameatx_np(into, temporaryName, into, targetName, overwrite ? 0 : UInt32(RENAME_EXCL))
            }
            if metadata.st_flags & immovable != 0 {
                try filaSetFlags(metadata.st_flags, of: targetName, in: into, path: target)
            }
            if cloned { tally.finishedItem() }
        } catch var failure as FilaFailure {
            try operations.discardTemporary(temporary)
            if let path = failure.path { failure.path = filaReplacingPrefix(temporary, with: target, in: path) }
            throw failure
        } catch {
            try operations.discardTemporary(temporary)
            throw error
        }
    }

    private func move(_ source: String, to target: String, overwrite: Bool, tally: JobTally) throws {
        let failure = try filaRename(source, to: target, flags: overwrite ? 0 : UInt32(RENAME_EXCL))
        if failure == 0 {
            tally.finishedItem()
            return
        }
        guard failure == EXDEV else { throw FilaFailure(errno: failure, path: target) }
        try copy(source, to: target, overwrite: overwrite, tally: tally)
        if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
        try removeTree(source, tally: tally)
    }

    private func delete(_ source: String, tally: JobTally) throws {
        guard request.useTrash else { return try removeTree(source, tally: tally) }
        try moveIntoTrash(source, at: trashDirectory(for: source), tally: tally)
    }

    // MARK: - libSystem

    private func copyTree(_ source: String, to target: String, tally: JobTally) throws {
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(filaCopyProgress, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(tally).toOpaque())
        var from = stat()
        var onto = stat()
        tally.clonesInPlace = lstat(source, &from) == 0 && stat(FilaPath.directory(of: target), &onto) == 0
            && from.st_dev == onto.st_dev
        defer { tally.clonesInPlace = false }

        let flags = COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_EXCL | COPYFILE_DATA_SPARSE
            | COPYFILE_CLONE
        let result = copyfile(source, target, state, copyfile_flags_t(flags))
        if let failure = tally.failure { throw failure }
        guard result == 0 else {
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            let code = Darwin.errno
            throw FilaFailure(errno: code, path: filaCopyFailurePath(code, source: source, destination: target))
        }
    }

    private func removeTree(_ source: String, tally: JobTally) throws {
        let state = removefile_state_alloc()
        defer { removefile_state_free(state) }
        removefile_state_set(
            state,
            UInt32(REMOVEFILE_STATE_CONFIRM_CALLBACK),
            unsafeBitCast(filaRemoveProgress, to: UnsafeRawPointer.self),
        )
        removefile_state_set(state, UInt32(REMOVEFILE_STATE_CONFIRM_CONTEXT), Unmanaged.passUnretained(tally).toOpaque())
        // Verify parent is symlink-free (`O_NOFOLLOW_ANY`) before invoking path-based `removefile(3)`.
        try filaWithDirectory(FilaPath.directory(of: source)) { _ in }
        try filaCheck(source) { removefile(source, state, removefile_flags_t(REMOVEFILE_RECURSIVE)) }
        if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
    }

    // MARK: - Trash

    private func trashDirectory(for path: String) throws -> String {
        // `statfs` on parent, not item, because `statfs` follows symlinks (dangling links would fail ENOENT).
        var volume = statfs()
        let container = FilaPath.directory(of: path)
        guard statfs(container, &volume) == 0 else { throw FilaFailure(errno: Darwin.errno, path: container) }
        let base = try operations.trashBase(volumeMountPoint: filaText(volume.f_mntonname))
        let trash = try operations.resolveForWrite(FilaTrash.directory(under: base))
        if mkdir(trash, 0o700) != 0 {
            guard Darwin.errno == EEXIST else { throw FilaFailure(errno: Darwin.errno, path: trash) }
        }
        var metadata = stat()
        try filaCheck(trash) { lstat(trash, &metadata) }
        guard metadata.st_mode & S_IFMT == S_IFDIR else { throw FilaFailure(errno: ENOTDIR, path: trash) }
        return trash
    }

    private func moveIntoTrash(_ source: String, at directory: String, tally: JobTally) throws {
        guard source != directory, !FilaGuard.isAncestor(source, of: directory) else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: source)
        }
        let name = FilaPath.name(of: source)
        let from = try filaOpenDirectory(FilaPath.directory(of: source))
        defer { close(from) }
        let into = try filaOpenDirectory(directory)
        defer { close(into) }
        for suffix in 0 ..< 1000 {
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            let trashName = FilaTrash.itemName(name, suffix: suffix)
            let candidate = try operations.resolveForWrite(FilaPath.join(directory, trashName))
            if renameatx_np(from, name, into, trashName, UInt32(RENAME_EXCL)) == 0 {
                try? recordOrigin(source, on: candidate, keepingExisting: FilaPath.directory(of: source) == directory)
                tally.finishedItem()
                return
            }
            let failure = Darwin.errno
            if failure == EEXIST { continue }
            guard failure == EXDEV else { throw FilaFailure(errno: failure, path: candidate) }
            var existing = stat()
            if fstatat(into, trashName, &existing, AT_SYMLINK_NOFOLLOW) == 0 { continue }
            guard Darwin.errno == ENOENT else { throw FilaFailure(errno: Darwin.errno, path: candidate) }
            do {
                try copy(source, to: candidate, overwrite: false, tally: tally) { temporary in
                    try self.recordOrigin(source, on: temporary, keepingExisting: false)
                }
            } catch let error as FilaFailure where error.systemError == EEXIST {
                continue
            }
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            try removeTree(source, tally: tally)
            return
        }
        throw FilaFailure(code: .operationFailed, systemError: EEXIST, path: FilaPath.join(directory, name))
    }

    private func recordOrigin(_ source: String, on trashed: String, keepingExisting: Bool) throws {
        var metadata = stat()
        try filaCheck(trashed) { lstat(trashed, &metadata) }
        guard metadata.st_mode & S_IFMT == S_IFDIR || metadata.st_nlink == 1 else {
            throw FilaFailure(errno: EMLINK, path: trashed)
        }
        if keepingExisting { return }
        try operations.setAttributes(AttributeChange(extendedAttribute: (FilaTrash.originAttribute, Data(source.utf8))), at: trashed)
        if let identity = request.trashID {
            try operations.setAttributes(
                AttributeChange(extendedAttribute: (FilaTrash.jobAttribute, Data(identity.uuidString.utf8))),
                at: trashed,
            )
        } else {
            _ = try? operations.setAttributes(AttributeChange(extendedAttribute: (FilaTrash.jobAttribute, nil)), at: trashed)
        }
    }

    private func restoreTarget(for source: String) throws -> String {
        var volume = statfs()
        let parent = FilaPath.directory(of: source)
        try filaCheck(parent) { statfs(parent, &volume) }
        let base = try operations.trashBase(volumeMountPoint: filaText(volume.f_mntonname))
        let directory = try operations.resolveForWrite(FilaTrash.directory(under: base))
        guard parent == directory else { throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: source) }
        if let identity = request.trashID {
            let recorded = try operations.extendedAttribute(FilaTrash.jobAttribute, at: source)
            guard recorded == Data(identity.uuidString.utf8) else { throw FilaFailure(code: .notFound, path: source) }
        }
        let data = try operations.extendedAttribute(FilaTrash.originAttribute, at: source)
        guard let origin = String(data: data, encoding: .utf8), origin.utf8.first == UInt8(ascii: "/") else {
            throw FilaFailure(errno: ENOATTR, path: source)
        }
        let target = try operations.resolveForWrite(origin)
        guard target != directory, !FilaGuard.isAncestor(directory, of: target), !FilaGuard.isAncestor(source, of: target) else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: target)
        }
        var metadata = stat()
        if lstat(target, &metadata) == 0 { throw FilaFailure(errno: EEXIST, path: target) }
        guard Darwin.errno == ENOENT else { throw FilaFailure(errno: Darwin.errno, path: target) }
        return target
    }

    private func clearTrashRecord(at path: String) {
        for name in [FilaTrash.originAttribute, FilaTrash.jobAttribute] {
            _ = try? operations.setAttributes(AttributeChange(extendedAttribute: (name, nil)), at: path)
        }
    }
}

func filaReplacingPrefix(_ prefix: String, with replacement: String, in path: String) -> String {
    if path == prefix { return replacement }
    let head = Array((prefix + "/").utf8)
    let bytes = Array(path.utf8)
    guard bytes.starts(with: head) else { return path }
    return replacement + "/" + String(decoding: bytes[head.count...], as: UTF8.self)
}

func filaSameVolume(_ first: String, _ second: String) -> Bool {
    var one = stat()
    var other = stat()
    guard lstat(first, &one) == 0, lstat(second, &other) == 0 else { return false }
    return one.st_dev == other.st_dev
}
