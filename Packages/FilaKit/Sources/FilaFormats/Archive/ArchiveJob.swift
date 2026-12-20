import Darwin
import Dispatch
import FilaFileOps
import FilaProtocol
import Foundation

public final class ArchiveJob: @unchecked Sendable {
    private let request: JobRequest
    private let options: ArchiveOptions
    private let operations: FileOperations
    private let cancellation = NSLock()
    private var cancelled = false

    public private(set) var skippedItems: Int64 = 0

    public init(request: JobRequest, operations: FileOperations) {
        self.request = request
        options = request.archive ?? ArchiveOptions()
        self.operations = operations
    }

    public func cancel() {
        cancellation.lock()
        cancelled = true
        cancellation.unlock()
    }

    public var isCancelled: Bool {
        cancellation.lock()
        defer { cancellation.unlock() }
        return cancelled
    }

    public func run(
        report: @escaping (JobProgress) -> Void,
        note: @escaping (String) -> Void = { _ in },
    ) -> FilaFailure {
        let progress = Progress(report: report)
        do {
            switch request.kind {
            case .compress: try compress(progress)
            case .extract: try extract(progress, note: note)
            default: throw FilaFailure(code: .invalidRequest, systemError: EINVAL)
            }
            progress.flush()
            return FilaFailure(code: .success)
        } catch let failure as FilaFailure {
            return failure
        } catch let failure as FormatFailure {
            note(ArchivePath.displayName("libarchive: \(failure)"))
            return Self.outcome(for: failure, path: progress.currentPath)
        } catch {
            return FilaFailure(code: .operationFailed)
        }
    }

    private static func outcome(for failure: FormatFailure, path: String) -> FilaFailure {
        switch failure {
        case .cancelled: FilaFailure(code: .cancelled, path: path)
        case .wrongPassword: FilaFailure(code: .wrongPassword, path: path)
        case let .system(code): FilaFailure(errno: code, path: path)
        case .tooLarge: FilaFailure(code: .operationFailed, systemError: EFBIG, path: path)
        case .damaged, .unsupported, .notRecognised: FilaFailure(code: .operationFailed, systemError: EFTYPE, path: path)
        }
    }

    private func checkCancelled(_ path: @autoclosure () -> String) throws {
        if isCancelled { throw FilaFailure(code: .cancelled, path: path()) }
    }

    // MARK: - Compress

    private func compress(_ progress: Progress) throws {
        guard let destination = request.destination else { throw FilaFailure(code: .invalidRequest) }
        let target = try FilaPath.canonical(destination)
        guard !filaExists(target) else { throw FilaFailure(code: .operationFailed, systemError: EEXIST, path: target) }

        let members = try collect()
        progress.total(bytes: members.reduce(0) { $0 + $1.byteCount }, items: Int64(members.count))

        let temporary = FilaPath.join(FilaPath.directory(of: target), ".fila-archive-\(UUID().uuidString)")
        let descriptor = try operations.open(temporary, flags: O_WRONLY | O_CREAT | O_EXCL, mode: 0o600)
        defer { close(descriptor) }
        do {
            try write(members, to: descriptor, progress: progress)
            try operations.setAttributes(.newItemDefaults, at: temporary)
            try synchronize(descriptor, path: temporary)
            try checkCancelled(target)
            try operations.rename(temporary, to: target, exclusive: true)
        } catch {
            unlink(temporary)
            throw error
        }
    }

    private struct Member {
        var name: String
        var path: String
        var kind: FileKind
        var mode: mode_t
        var modified: Date
        var byteCount: Int64
        var linkTarget: String?
    }

    private func collect() throws -> [Member] {
        var members: [Member] = []
        for source in request.sources {
            let path = try FilaPath.canonical(source)
            try append(path, as: FilaPath.name(of: path), into: &members)
        }
        return members
    }

    private func append(_ path: String, as name: String, into members: inout [Member]) throws {
        try checkCancelled(path)
        guard !ArchivePath.isFinderMetadata(name) else { return }
        var metadata = stat()
        try filaCheck(path) { lstat(path, &metadata) }
        let kind = FileKind(modeBits: metadata.st_mode)
        var linkTarget: String?
        if kind == .symbolicLink {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = readlink(path, &buffer, buffer.count - 1)
            guard length > 0 else { throw FilaFailure(errno: Darwin.errno, path: path) }
            linkTarget = String(cString: buffer)
        }
        guard members.count < ArchiveReader.maximumEntryCount else { throw FilaFailure(errno: E2BIG, path: path) }
        members.append(Member(
            name: name,
            path: path,
            kind: kind,
            // Strip setuid/setgid so archived mobile files cannot unpack as setuid-root.
            mode: metadata.st_mode & 0o1777,
            modified: Date(timeIntervalSince1970: Double(metadata.st_mtimespec.tv_sec)),
            byteCount: kind == .regular ? Int64(metadata.st_size) : 0,
            linkTarget: linkTarget,
        ))
        guard kind == .directory else { return }
        guard let handle = opendir(path) else { throw FilaFailure(errno: Darwin.errno, path: path) }
        var names: [String] = []
        Darwin.errno = 0
        while let entry = readdir(handle) {
            let child = filaText(entry.pointee.d_name)
            if child != ".", child != ".." { names.append(child) }
        }
        let failed = Darwin.errno
        closedir(handle)
        guard failed == 0 else { throw FilaFailure(errno: failed, path: path) }
        for child in names.sorted() {
            try append(FilaPath.join(path, child), as: name + "/" + child, into: &members)
        }
    }

    private func write(_ members: [Member], to descriptor: Int32, progress: Progress) throws {
        let writer = try ArchiveWriter(
            descriptor: descriptor,
            format: options.format,
            zipCompression: options.zipCompression,
            encryption: options.encryption,
            password: options.password,
        )
        for member in members {
            try checkCancelled(member.path)
            progress.beginItem(member.path)
            switch member.kind {
            case .directory:
                try writer.addDirectory(member.name, mode: member.mode, modified: member.modified)
            case .symbolicLink:
                guard let target = member.linkTarget, !target.isEmpty else {
                    throw FilaFailure(code: .operationFailed, systemError: EINVAL, path: member.path)
                }
                try writer.addSymbolicLink(member.name, target: target, mode: member.mode, modified: member.modified)
            case .regular:
                let source = try operations.open(member.path, flags: O_RDONLY | O_NONBLOCK | O_NOFOLLOW, mode: 0)
                defer { close(source) }
                try writer.addFile(member.name, from: source, mode: member.mode, modified: member.modified) { done, _ in
                    progress.fileProgress(done)
                    return !self.isCancelled
                }
            case .fifo, .socket, .blockDevice, .characterDevice, .unknown:
                throw FilaFailure(code: .operationFailed, systemError: EFTYPE, path: member.path)
            }
            progress.finishedItem(bytes: member.byteCount)
        }
        try writer.finish()
    }

    // MARK: - Extract

    private func extract(_ progress: Progress, note: (String) -> Void) throws {
        guard let source = request.sources.first, let destination = request.destination else {
            throw FilaFailure(code: .invalidRequest)
        }
        let archive = try FilaPath.canonical(source)
        let descriptor = try operations.open(archive, flags: O_RDONLY | O_NONBLOCK, mode: 0)
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { throw FilaFailure(errno: errno, path: archive) }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw FilaFailure(errno: EINVAL, path: archive) }
        let reader = try ArchiveReader(descriptor: descriptor, name: FilaPath.name(of: archive), password: options.password)
        let publication = try options.organizeExtraction == true
            ? ArchiveExtractionDestination(directory: destination, operations: operations) : nil
        defer {
            do { try publication?.discard() }
            catch { note("could not remove extraction temporary: \(error)") }
        }
        let placement = try publication.map {
            try Placement(operations: operations, directory: $0.workspace, path: $0.temporary, overwrite: false)
        } ?? Placement(operations: operations, creating: destination, overwrite: request.overwrite)

        var wanted = options.members.map { selection in
            Dictionary(selection.map { ($0.index, $0.declaredPath) }, uniquingKeysWith: { first, _ in first })
        }
        progress.total(bytes: 0, items: Int64(wanted?.count ?? 0))

        var links: [ArchiveEntry] = []
        var index: Int64 = -1
        var remainingMetadata = ArchiveReader.maximumListingByteCount
        while wanted?.isEmpty != true, let entry = try reader.next() {
            index += 1
            guard index < ArchiveReader.maximumEntryCount else { throw FilaFailure(errno: E2BIG, path: archive) }
            let retainedBytes = entry.declaredPath.utf8.count
                + (entry.linkTarget?.utf8.count ?? 0)
                + (entry.hardLinkTarget?.utf8.count ?? 0)
            guard retainedBytes <= remainingMetadata else { throw FilaFailure(errno: E2BIG, path: archive) }
            remainingMetadata -= retainedBytes
            try checkCancelled(ArchivePath.displayName(entry.declaredPath))
            if wanted != nil {
                guard let listed = wanted?.removeValue(forKey: index) else { continue }
                guard listed == entry.declaredPath else {
                    skip(entry.declaredPath, "the archive changed after it was listed", note: note)
                    progress.finishedItem(bytes: 0)
                    continue
                }
            }
            guard !entry.isRootDirectory, !entry.isFinderMetadata else { continue }
            progress.beginItem(entry.declaredPath)
            // Defer symlinks until after regular files/dirs so later entries cannot traverse them.
            if entry.isSymbolicLink {
                links.append(entry)
                continue
            }
            try place(entry, with: placement, from: reader, progress: progress, note: note)
        }
        for (_, declaredPath) in (wanted ?? [:]).sorted(by: { $0.key < $1.key }) {
            skip(declaredPath, "the archive changed after it was listed", note: note)
            progress.finishedItem(bytes: 0)
        }
        for entry in links {
            try checkCancelled(ArchivePath.displayName(entry.declaredPath))
            progress.beginItem(entry.declaredPath)
            try place(entry, with: placement, from: reader, progress: progress, note: note)
        }
        let deferred = try placement.finish(deferringTopLevel: publication != nil)
        try publication?.publish(archiveName: archive, topLevelModes: deferred) { try self.checkCancelled(archive) }
    }

    private func place(
        _ entry: ArchiveEntry,
        with placement: Placement,
        from reader: ArchiveReader,
        progress: Progress,
        note: (String) -> Void,
    ) throws {
        do {
            try placement.place(entry, from: reader) { done, _ in
                progress.fileProgress(done)
                return !self.isCancelled
            }
        } catch let skipped as Placement.Skipped {
            skip(entry.declaredPath, skipped.reason, note: note)
        }
        progress.finishedItem(bytes: entry.byteCount ?? 0)
    }

    private func skip(_ declaredPath: String, _ reason: String, note: (String) -> Void) {
        skippedItems += 1
        note("skipped “\(ArchivePath.displayName(declaredPath))”: \(reason)")
    }

    private final class Progress {
        private let report: (JobProgress) -> Void
        private var bytesTotal: Int64 = 0
        private var itemsTotal: Int64 = 0
        private var completedBytes: Int64 = 0
        private var currentFileBytes: Int64 = 0
        private var itemsDone: Int64 = 0
        private(set) var currentPath = ""
        private var lastReport = DispatchTime(uptimeNanoseconds: 1)

        init(report: @escaping (JobProgress) -> Void) { self.report = report }

        func total(bytes: Int64, items: Int64) { bytesTotal = bytes; itemsTotal = items }

        func beginItem(_ path: String) {
            currentPath = ArchivePath.displayName(path)
            currentFileBytes = 0
            emit(throttled: true)
        }

        func fileProgress(_ bytes: Int64) { currentFileBytes = bytes; emit(throttled: true) }

        func finishedItem(bytes: Int64) {
            completedBytes += bytes
            currentFileBytes = 0
            itemsDone += 1
            emit(throttled: true)
        }

        func flush() { emit(throttled: false) }

        private func emit(throttled: Bool) {
            let now = DispatchTime.now()
            if throttled, now.uptimeNanoseconds &- lastReport.uptimeNanoseconds < 100_000_000 { return }
            lastReport = now
            report(JobProgress(
                bytesDone: min(bytesTotal > 0 ? bytesTotal : .max, completedBytes + currentFileBytes),
                bytesTotal: bytesTotal,
                itemsDone: itemsDone,
                itemsTotal: itemsTotal,
                currentPath: currentPath,
            ))
        }
    }
}

// Descriptor-anchored placement: walks destination components via *at + O_NOFOLLOW so root never follows symlinks.
private final class Placement {
    struct Skipped: Error { var reason: String }

    private let operations: FileOperations
    private let destination: String
    private let root: Int32
    private let overwrite: Bool
    private let owner = AttributeChange.newItemDefaults
    private var created: Set<String> = []
    private var directoryPermissions: [String: mode_t] = [:]
    private var planted: Set<String> = []
    private var recent: (relative: String, descriptor: Int32)?

    init(operations: FileOperations, directory: Int32, path: String, overwrite: Bool) throws {
        root = try filaCheck(path) { fcntl(directory, F_DUPFD_CLOEXEC, 0) }
        self.operations = operations
        destination = path
        self.overwrite = overwrite
    }

    convenience init(operations: FileOperations, creating destination: String, overwrite: Bool) throws {
        do { try operations.create(.directory, at: destination) }
        catch let failure as FilaFailure where failure.systemError == EEXIST {}
        let resolved = try FilaPath.resolve(destination)
        let descriptor = try operations.open(resolved, flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW, mode: 0)
        defer { close(descriptor) }
        try self.init(operations: operations, directory: descriptor, path: resolved, overwrite: overwrite)
    }

    deinit {
        if let recent { close(recent.descriptor) }
        close(root)
    }

    func place(_ entry: ArchiveEntry, from reader: ArchiveReader, progress: @escaping ProgressHandler) throws {
        guard let relative = entry.relativePath else { throw Skipped(reason: "it points outside the destination") }
        guard entry.hardLinkTarget == nil else { throw Skipped(reason: "it is a hard link") }
        try refuseAPathThroughAPlantedLink(relative)
        guard FilaPath.join(destination, relative).utf8.count < MAXPATHLEN else { throw failure(ENAMETOOLONG, relative) }

        switch entry.kind {
        case .directory:
            _ = try directory(relative)
            if created.contains(relative) { directoryPermissions[relative] = entry.permissions }
        case .symbolicLink:
            guard let linkTarget = entry.linkTarget, !linkTarget.isEmpty else {
                throw Skipped(reason: "it is a symbolic link with no target")
            }
            let (parent, name) = try self.parent(of: relative)
            guard try overwrite || existing(name, in: parent, relative) == nil else {
                throw Skipped(reason: "an item with that name already exists")
            }
            try link(to: linkTarget, named: name, in: parent, relative)
            planted.insert(relative)
        case .regular:
            let (parent, name) = try self.parent(of: relative)
            guard try overwrite || existing(name, in: parent, relative) == nil else {
                throw Skipped(reason: "an item with that name already exists")
            }
            try write(from: reader, named: name, in: parent, relative, permissions: entry.permissions, progress: progress)
        case .fifo, .socket, .blockDevice, .characterDevice, .unknown:
            throw Skipped(reason: "it is not a file or a folder")
        }
    }

    func finish(deferringTopLevel: Bool = false) throws -> [String: mode_t] {
        var deferred: [String: mode_t] = [:]
        for (relative, mode) in directoryPermissions.sorted(by: { $0.key.count > $1.key.count }) {
            if deferringTopLevel, !relative.utf8.contains(UInt8(ascii: "/")) {
                deferred[relative] = mode
                continue
            }
            let descriptor = try directory(relative, creating: false)
            try check(relative) { fchmod(descriptor, mode) }
        }
        return deferred
    }

    private func parent(of relative: String) throws -> (descriptor: Int32, name: String) {
        var components = ArchivePath.components(of: relative)
        let name = try component(components.removeLast())
        return try (directory(components.joined(separator: "/")), name)
    }

    private func component(_ name: String) throws -> String {
        guard ArchivePath.isComponent(name) else { throw Skipped(reason: "it points outside the destination") }
        return name
    }

    private func refuseAPathThroughAPlantedLink(_ relative: String) throws {
        guard !planted.isEmpty else { return }
        var ancestor = ""
        for component in ArchivePath.components(of: relative).dropLast() {
            ancestor = ancestor.isEmpty ? component : ancestor + "/" + component
            guard !planted.contains(ancestor) else {
                throw Skipped(reason: "it would be written through a symbolic link in the archive")
            }
        }
    }

    private func write(
        from reader: ArchiveReader,
        named name: String,
        in parent: Int32,
        _ relative: String,
        permissions: mode_t,
        progress: @escaping ProgressHandler,
    ) throws {
        let temporary = ".fila-tmp-\(UUID().uuidString)"
        let descriptor = try check(relative) {
            openat(parent, temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        defer { close(descriptor) }
        do {
            try reader.read(into: descriptor, progress: progress)
            // Owner before mode: chown clears setuid/setgid.
            if owner.ownerID != nil || owner.groupID != nil {
                try check(relative) { fchown(descriptor, owner.ownerID ?? uid_t.max, owner.groupID ?? gid_t.max) }
            }
            try check(relative) { fchmod(descriptor, permissions) }
            try synchronize(descriptor, path: ArchivePath.displayName(FilaPath.join(destination, relative)))
            try publish(temporary, as: name, in: parent, relative, file: descriptor)
        } catch {
            unlinkat(parent, temporary, 0)
            throw error
        }
    }

    private func link(to target: String, named name: String, in parent: Int32, _ relative: String) throws {
        let temporary = ".fila-tmp-\(UUID().uuidString)"
        try check(relative) { symlinkat(target, parent, temporary) }
        do {
            if owner.ownerID != nil || owner.groupID != nil {
                try check(relative) { fchownat(parent, temporary, owner.ownerID ?? uid_t.max, owner.groupID ?? gid_t.max, AT_SYMLINK_NOFOLLOW) }
            }
            try publish(temporary, as: name, in: parent, relative, file: nil)
        } catch {
            unlinkat(parent, temporary, 0)
            throw error
        }
    }

    private func publish(_ temporary: String, as name: String, in parent: Int32, _ relative: String, file: Int32?) throws {
        guard overwrite, let original = try existing(name, in: parent, relative) else {
            guard renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0 else {
                guard errno == EEXIST else { throw failure(errno, relative) }
                throw Skipped(reason: "an item with that name already exists")
            }
            return
        }
        guard original.st_mode & S_IFMT != S_IFDIR else { throw failure(EISDIR, relative) }
        _ = try operations.resolveForDestruction(FilaPath.join(destination, relative))
        if let file, original.st_mode & S_IFMT == S_IFREG {
            let previous = try check(relative) { openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
            defer { close(previous) }
            try check(relative) { fcopyfile(previous, file, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) }
            if geteuid() == 0 {
                try check(relative) { fchown(file, original.st_uid, original.st_gid) }
            }
        }
        try check(relative) { renameat(parent, temporary, parent, name) }
        // Apply BSD flags after rename: uchg on the temp would block rename.
        if let file, original.st_flags != 0 {
            if geteuid() == 0 {
                try check(relative) { fchflags(file, original.st_flags) }
            } else if fchflags(file, original.st_flags) != 0, errno != EPERM {
                throw failure(errno, relative)
            }
        }
    }

    private func existing(_ name: String, in parent: Int32, _ relative: String) throws -> stat? {
        var metadata = stat()
        guard fstatat(parent, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
            guard errno == ENOENT else { throw failure(errno, relative) }
            return nil
        }
        return metadata
    }

    private func directory(_ relative: String, creating: Bool = true) throws -> Int32 {
        guard !relative.isEmpty else { return root }
        if let recent, recent.relative == relative { return recent.descriptor }
        var current = root
        var walked = ""
        do {
            for component in ArchivePath.components(of: relative) {
                walked = walked.isEmpty ? component : walked + "/" + component
                let next = try child(component, of: current, walked, creating: creating)
                if current != root { close(current) }
                current = next
            }
        } catch {
            if current != root { close(current) }
            throw error
        }
        if let recent { close(recent.descriptor) }
        recent = (relative, current)
        return current
    }

    private func child(_ name: String, of parent: Int32, _ relative: String, creating: Bool) throws -> Int32 {
        let name = try component(name)
        var made = false
        if creating {
            if mkdirat(parent, name, 0o755) == 0 {
                made = true
            } else if errno != EEXIST {
                throw failure(errno, relative)
            }
        }
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            guard code == ENOTDIR || code == ELOOP else { throw failure(code, relative) }
            throw Skipped(reason: "“\(ArchivePath.displayName(relative))” already exists and is not a folder")
        }
        if made {
            created.insert(relative)
            if owner.ownerID != nil || owner.groupID != nil {
                guard fchown(descriptor, owner.ownerID ?? uid_t.max, owner.groupID ?? gid_t.max) == 0 else {
                    let code = errno
                    close(descriptor)
                    throw failure(code, relative)
                }
            }
        }
        return descriptor
    }

    private func failure(_ code: Int32, _ relative: String) -> FilaFailure {
        FilaFailure(errno: code, path: ArchivePath.displayName(FilaPath.join(destination, relative)))
    }

    @discardableResult
    private func check(_ relative: String, _ body: () -> Int32) throws -> Int32 {
        let result = body()
        guard result >= 0 else { throw failure(errno, relative) }
        return result
    }
}

private func synchronize(_ descriptor: Int32, path: String) throws {
    while fsync(descriptor) != 0 {
        if errno != EINTR { throw FilaFailure(errno: errno, path: path) }
    }
}
