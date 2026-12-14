import FilaClient
import FilaFileOps
import FilaProtocol
import Foundation

final class DescriptorFile {
    let byteCount: Int64
    let identity: FileIdentity

    private let descriptor: Int32
    private var isClosed = false

    init(descriptor: Int32) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            let failure = errno
            Darwin.close(descriptor)
            throw ViewerFailure.readFailed(failure)
        }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size >= 0 else {
            Darwin.close(descriptor)
            throw ViewerFailure.readFailed(EINVAL)
        }
        self.descriptor = descriptor
        byteCount = Int64(status.st_size)
        identity = FileIdentity(
            inode: UInt64(status.st_ino),
            size: Int64(status.st_size),
            modified: Double(status.st_mtimespec.tv_sec) + Double(status.st_mtimespec.tv_nsec) / 1_000_000_000,
        )
    }

    static func open(
        _ path: String,
        flags: Int32 = O_RDONLY,
        mode: mode_t = 0o644,
        link: any LocalFileAccess,
    ) async throws -> DescriptorFile {
        try await DescriptorFile(descriptor: link.open(path, flags: flags, mode: mode))
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        Darwin.close(descriptor)
    }

    deinit { close() }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard !isClosed else { throw ViewerFailure.readFailed(EBADF) }
        guard offset >= 0, count >= 0 else { throw ViewerFailure.readFailed(EINVAL) }
        guard count > 0, offset < byteCount else { return Data() }
        let count = min(count, Int(byteCount - offset))
        var buffer = Data(count: count)
        var filled = 0
        try buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while filled < count {
                let got = pread(descriptor, base + filled, count - filled, off_t(offset) + off_t(filled))
                if got < 0 {
                    if errno == EINTR { continue }
                    throw ViewerFailure.readFailed(errno)
                }
                if got == 0 { break }
                filled += got
            }
        }
        // Re-wrap so downstream parsers get zero-based Data indices.
        return Data(buffer.prefix(filled))
    }

    func readAll(limit: Int64) throws -> Data {
        guard byteCount <= limit else { throw ViewerFailure.tooLarge(byteCount: byteCount, limit: limit) }
        let data = try read(at: 0, count: Int(byteCount))
        var current = stat()
        guard fstat(descriptor, &current) == 0 else { throw ViewerFailure.readFailed(errno) }
        guard data.count == byteCount, current.st_size == byteCount else { throw ViewerFailure.readFailed(EIO) }
        return data
    }

    func write(_ data: Data) throws {
        guard !isClosed else { throw ViewerFailure.writeFailed(EBADF) }
        try StorageSpace.requireAvailable(Int64(data.count), descriptor: descriptor)
        var written = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while written < data.count {
                let put = pwrite(descriptor, base + written, data.count - written, off_t(written))
                if put < 0 {
                    if errno == EINTR { continue }
                    throw ViewerFailure.writeFailed(errno)
                }
                if put == 0 { throw ViewerFailure.writeFailed(ENOSPC) }
                written += put
            }
        }
        while fsync(descriptor) != 0 {
            if errno != EINTR { throw ViewerFailure.writeFailed(errno) }
        }
    }

    func duplicate() throws -> Int32 {
        guard !isClosed else { throw ViewerFailure.readFailed(EBADF) }
        let copy = dup(descriptor)
        guard copy >= 0 else { throw ViewerFailure.readFailed(errno) }
        return copy
    }
}

enum ViewerFailure: LocalizedError {
    case readFailed(Int32)
    case writeFailed(Int32)
    case tooLarge(byteCount: Int64, limit: Int64)
    case unsupportedContent(String)

    var errorDescription: String? {
        switch self {
        case .readFailed:
            String(localized: "Unable to read this file. Try opening it again.")
        case .writeFailed:
            String(localized: "Unable to save this file. Try again.")
        case let .tooLarge(byteCount, limit):
            String(
                format: String(localized: "This file is too large (%@). The viewer supports files up to %@."),
                FilePresentation.byteLabel(byteCount),
                FilePresentation.byteLabel(limit),
            )
        case let .unsupportedContent(reason):
            reason
        }
    }
}
