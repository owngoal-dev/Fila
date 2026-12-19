import Darwin
import FilaBackendKit
import FilaProtocol
import Foundation

final class LocalFileServiceAdapter: FileService, @unchecked Sendable {
    private let access: any LocalFileAccess
    private let rootPath: String
    private let observation: DirectoryObservation

    static let chunkSize = 1 << 20

    init(access: any LocalFileAccess, rootPath: String, observation: DirectoryObservation) {
        self.access = access
        self.rootPath = rootPath
        self.observation = observation
    }

    func absolutePath(_ path: ServicePath) -> String {
        guard !path.isRoot else { return rootPath }
        return (rootPath == "/" ? "" : rootPath) + "/" + path.components.joined(separator: "/")
    }

    func servicePath(forAbsolute absolute: String) -> ServicePath? {
        if rootPath == "/" { return try? ServicePath(absolute) }
        // Compare UTF-8 bytes so a leading combining mark is not glued to the slash.
        for candidate in LocalFileBackend.pathAliases(for: rootPath) {
            if absolute == candidate || absolute.utf8.starts(with: (candidate + "/").utf8) {
                return try? ServicePath(String(decoding: absolute.utf8.dropFirst(candidate.utf8.count), as: UTF8.self))
            }
        }
        return nil
    }

    func changes(in directory: ServicePath) async throws -> AsyncThrowingStream<Void, Error> {
        let access = access
        let path = absolutePath(directory)
        // Trailing `/.` resolves symlinked folders (e.g. `/etc`, `/var/jb`) so we stat the folder, not the link.
        let probe = path == "/" ? path : path + "/."
        return await observation.subscribe(path) { try await access.details(of: probe).node.modified }
    }

    func list(_ directory: ServicePath) async throws -> FileListing {
        let access = access
        let path = absolutePath(directory)
        return FileListing {
            let cursor = ListingCursor()
            return FileListing.Source(
                next: {
                    guard let current = cursor.next else { return nil }
                    let page = try await access.list(directory: path, cursor: current)
                    cursor.next = page.isFinal ? nil : page.cursor
                    return page.entries.map(FileEntry.init(node:))
                },
                close: {
                    guard let open = cursor.takeOpen() else { return }
                    try? await access.closeDirectory(cursor: open)
                },
            )
        }
    }

    func details(_ path: ServicePath) async throws -> FileEntry {
        try await FileEntry(node: access.details(of: absolutePath(path)).node)
    }

    func copyContents(
        of path: ServicePath,
        to descriptor: Int32,
        progress: @escaping @Sendable (TransferProgress) -> Void,
    ) async throws {
        let source = absolutePath(path)
        let input = try await access.open(source, flags: O_RDONLY)
        defer { close(input) }
        let expected = try Self.regularFileSize(input, path: source)
        try await DescriptorIO.blocking { isCancelled in
            try Self.pump(from: input, to: descriptor, expected: expected, isCancelled: isCancelled, progress: progress)
        }
    }

    private static func regularFileSize(_ descriptor: Int32, path: String) throws -> Int64 {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw FilaFailure(errno: errno, path: path) }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw FilaFailure(errno: status.st_mode & S_IFMT == S_IFDIR ? EISDIR : EINVAL, path: path)
        }
        return Int64(status.st_size)
    }

    private static func pump(
        from input: Int32,
        to output: Int32,
        expected: Int64,
        isCancelled: () -> Bool,
        progress: @escaping @Sendable (TransferProgress) -> Void,
    ) throws {
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var completed: Int64 = 0
        while true {
            if isCancelled() { throw CancellationError() }
            let count = buffer.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw FilaFailure(errno: errno)
            }
            if count == 0 { break }
            var written = 0
            while written < count {
                if isCancelled() { throw CancellationError() }
                let wrote = buffer.withUnsafeBytes { write(output, $0.baseAddress! + written, count - written) }
                if wrote < 0 {
                    if errno == EINTR { continue }
                    throw FilaFailure(errno: errno)
                }
                guard wrote > 0 else { throw FilaFailure(errno: EIO) }
                written += wrote
            }
            completed += Int64(count)
            progress(TransferProgress(completed: completed, expected: expected))
        }
    }

    private final class ListingCursor: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64? = 0

        var next: UInt64? {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); defer { lock.unlock() }; value = newValue }
        }

        func takeOpen() -> UInt64? {
            lock.lock()
            defer { lock.unlock() }
            defer { value = nil }
            guard let open = value, open != 0 else { return nil }
            return open
        }
    }
}

extension LocalFileServiceAdapter: WritableFileService, DescriptorFileService {
    func openForReading(_ path: ServicePath) async throws -> Int32 {
        let source = absolutePath(path)
        let descriptor = try await access.open(source, flags: O_RDONLY | O_NOFOLLOW)
        do {
            _ = try Self.regularFileSize(descriptor, path: source)
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    func createDirectory(_ directory: ServicePath) async throws {
        try await classifying(directory) { try await access.create(.directory, at: absolutePath(directory)) }
    }

    func writeFile(
        from descriptor: Int32,
        size: Int64,
        to destination: ServicePath,
        policy: PublishPolicy,
        progress: @escaping @Sendable (TransferProgress) -> Void,
    ) async throws {
        let target = absolutePath(destination)
        let temporary = (target as NSString).deletingLastPathComponent + "/.fila-transfer-" + UUID().uuidString
        let output = try await access.open(temporary, flags: O_CREAT | O_EXCL | O_WRONLY, mode: 0o600)
        do {
            do {
                try await DescriptorIO.blocking { isCancelled in
                    try Self.pump(from: descriptor, to: output, expected: size, isCancelled: isCancelled, progress: progress)
                    while fsync(output) != 0 {
                        if errno != EINTR { throw FilaFailure(errno: errno, path: temporary) }
                    }
                }
            } catch {
                close(output)
                throw error
            }
            close(output)
            try Task.checkCancellation()
            switch policy {
            case .failIfExists:
                try await access.setAttributes(.newItemDefaults, at: temporary)
                try await access.rename(temporary, to: target, exclusive: true)
            case .replace:
                do {
                    try await access.replaceItem(at: target, withTemporary: temporary)
                } catch let failure as FilaFailure where failure.systemError == ELOOP {
                    // `replaceItem` refuses symlinks; replace the link entry itself without following it.
                    guard try await Self.isLink(target, access: access) else { throw failure }
                    try await access.setAttributes(.newItemDefaults, at: temporary)
                    try await access.rename(temporary, to: target, exclusive: false)
                }
            }
        } catch let failure as FilaFailure {
            try? await access.remove(temporary, directory: false)
            throw Self.classify(failure, at: destination)
        } catch {
            try? await access.remove(temporary, directory: false)
            throw error
        }
    }

    func removeFile(_ path: ServicePath) async throws {
        try await classifying(path) { try await access.remove(absolutePath(path), directory: false) }
    }

    func removeEmptyDirectory(_ path: ServicePath) async throws {
        try await classifying(path) { try await access.remove(absolutePath(path), directory: true) }
    }

    func move(_ source: ServicePath, to destination: ServicePath, policy: PublishPolicy) async throws {
        do {
            try await access.rename(absolutePath(source), to: absolutePath(destination), exclusive: policy == .failIfExists)
        } catch let failure as FilaFailure {
            throw Self.classify(failure, at: failure.systemError == ENOENT ? source : destination)
        }
    }

    private func classifying(_ path: ServicePath, _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch let failure as FilaFailure {
            throw Self.classify(failure, at: path)
        }
    }

    private static func isLink(_ path: String, access: any LocalFileAccess) async throws -> Bool {
        do {
            return try await access.details(of: path).node.kind == .symbolicLink
        } catch let failure as FilaFailure where failure.systemError == ENOENT {
            return false
        }
    }

    private static func classify(_ failure: FilaFailure, at path: ServicePath) -> Error {
        switch failure.systemError {
        case EEXIST: WriteFailure.alreadyExists(path)
        case ENOENT: WriteFailure.notFound(path)
        case ENOTEMPTY, EISDIR: WriteFailure.notEmpty(path)
        default: failure
        }
    }
}

public extension FileEntry {
    init(node: FileNode) {
        let kind: Kind = switch node.kind {
        case .regular: .file
        case .directory: .directory
        case .symbolicLink:
            .symbolicLink(resolved: node.link?.resolvedKind.map { target -> Kind.ResolvedKind in
                switch target {
                case .regular: .file
                case .directory: .directory
                default: .other
                }
            })
        default: .other
        }
        self.init(
            name: node.name,
            kind: kind,
            size: node.kind == .regular ? node.size : nil,
            modified: Date(timeIntervalSince1970: node.modified),
            isHidden: node.isHidden,
        )
    }
}
