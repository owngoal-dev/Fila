import ArchiveKit
import FilaFileOps
import FilaProtocol
import Foundation

private extension ArchiveFormat {
    func configure(_ handle: OpaquePointer, zipCompression: ZipCompression, encryption: ZipEncryption?) -> Int32 {
        if self == .zip {
            let status = archive_write_set_format_zip(handle)
            guard status == ARCHIVE_OK else { return status }
            let options = zipCompression.options + (encryption.map { "," + $0.options } ?? "")
            return archive_write_set_options(handle, options)
        }
        let status = archive_write_set_format_pax_restricted(handle)
        guard status == ARCHIVE_OK else { return status }
        let (filter, options): (Int32, String)
        switch self {
        case .tar: return ARCHIVE_OK
        case .tarZstd: (filter, options) = (archive_write_add_filter_zstd(handle), "zstd:compression-level=3,zstd:threads=1")
        case .tarGzip: (filter, options) = (archive_write_add_filter_gzip(handle), "gzip:compression-level=9")
        case .tarBzip2: (filter, options) = (archive_write_add_filter_bzip2(handle), "bzip2:compression-level=9")
        case .tarXz: (filter, options) = (archive_write_add_filter_xz(handle), "xz:compression-level=4,xz:threads=1")
        case .tarLzma: (filter, options) = (archive_write_add_filter_lzma(handle), "lzma:compression-level=4")
        case .tarLzip: (filter, options) = (archive_write_add_filter_lzip(handle), "lzip:compression-level=4")
        case .tarLz4: (filter, options) = (archive_write_add_filter_lz4(handle), "lz4:compression-level=9")
        case .zip: preconditionFailure("handled above")
        }
        // Require ARCHIVE_OK (not WARN) so libarchive never falls back to external subprocess helpers.
        guard filter == ARCHIVE_OK else { return filter }
        return archive_write_set_options(handle, options)
    }
}

private extension ZipCompression {
    var options: String {
        switch self {
        case .balanced: "zip:compression=deflate,zip:compression-level=6"
        case .smallest: "zip:compression=deflate,zip:compression-level=9"
        case .store: "zip:compression=store"
        }
    }
}

private extension ZipEncryption {
    var options: String {
        switch self {
        case .aes256: "zip:encryption=aes256"
        case .zipCrypto: "zip:encryption=zipcrypt"
        }
    }
}

public final class ArchiveWriter: @unchecked Sendable {
    private let handle: OpaquePointer
    private var isFinished = false
    private let output: ArchiveOutput

    public convenience init(
        descriptor: Int32,
        format: ArchiveFormat = .zip,
        zipCompression: ZipCompression = .balanced,
        encryption: ZipEncryption = .aes256,
        password: String? = nil,
    ) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw FormatFailure.damaged("fstat: errno \(errno)") }
        let password = password.flatMap { $0.isEmpty ? nil : $0 }
        guard password == nil || format == .zip else {
            throw FormatFailure.unsupported("a password on a \(format.filenameExtension) archive")
        }
        guard let handle = archive_write_new() else { throw FormatFailure.system(errno: ENOMEM) }
        let output = ArchiveOutput(descriptor: descriptor)
        do {
            let configuration: Int32
            do {
                configuration = try withArchiveLocale {
                    format.configure(handle, zipCompression: zipCompression, encryption: password == nil ? nil : encryption)
                }
            } catch {
                throw FormatFailure.damaged("locale: \(error)")
            }
            guard configuration == ARCHIVE_OK else {
                throw FormatFailure.damaged(
                    "format \(format.filenameExtension): "
                        + (archive_error_string(handle).map { String(cString: $0) } ?? "this archive format cannot be created"),
                )
            }
            try Self.check(handle, archive_write_set_bytes_in_last_block(handle, 1), step: "bytes in last block")
            if let password {
                try Self.check(handle, archive_write_set_passphrase(handle, password), step: "passphrase")
            }
            try Self.check(handle, archive_write_open(
                handle,
                Unmanaged.passUnretained(output).toOpaque(),
                nil,
                { _, context, buffer, count in
                    guard let context, let buffer else { return -1 }
                    return Unmanaged<ArchiveOutput>.fromOpaque(context).takeUnretainedValue().write(buffer, count: count)
                },
                nil,
            ), output: output, step: "open")
        } catch {
            _ = withExtendedLifetime(output) { archive_write_free(handle) }
            throw error
        }
        self.init(handle: handle, output: output)
    }

    private init(handle: OpaquePointer, output: ArchiveOutput) {
        self.handle = handle
        self.output = output
    }

    deinit { _ = withExtendedLifetime(output) { archive_write_free(handle) } }

    public func addDirectory(_ path: String, mode: mode_t = 0o755, modified: Date = Date()) throws {
        try append(path, filetype: S_IFDIR, mode: mode, modified: modified, byteCount: 0, linkTarget: nil, progress: nil) { nil }
    }

    public func addSymbolicLink(_ path: String, target: String, mode: mode_t = 0o777, modified: Date = Date()) throws {
        try append(path, filetype: S_IFLNK, mode: mode, modified: modified, byteCount: 0, linkTarget: target, progress: nil) { nil }
    }

    public func addData(_ path: String, _ data: Data, mode: mode_t = 0o644, modified: Date = Date()) throws {
        var sent = false
        try append(path, filetype: S_IFREG, mode: mode, modified: modified, byteCount: Int64(data.count), linkTarget: nil, progress: nil) {
            defer { sent = true }
            return sent ? nil : data
        }
    }

    public func addFile(
        _ path: String,
        from source: Int32,
        mode: mode_t? = nil,
        modified: Date? = nil,
        progress: ProgressHandler? = nil,
    ) throws {
        var status = stat()
        guard fstat(source, &status) == 0 else { throw FormatFailure.system(errno: errno) }
        let reader = try DescriptorReader(descriptor: source)
        var offset: Int64 = 0
        try append(
            path,
            filetype: S_IFREG,
            mode: mode ?? status.st_mode,
            modified: modified ?? Date(timeIntervalSince1970: Double(status.st_mtimespec.tv_sec)),
            byteCount: reader.byteCount,
            linkTarget: nil,
            progress: progress,
        ) {
            guard offset < reader.byteCount else { return nil }
            let chunk = try reader.readUpTo(at: offset, count: chunkByteCount)
            offset += Int64(chunk.count)
            return chunk.isEmpty ? nil : chunk
        }
    }

    public func finish() throws {
        guard !isFinished else { return }
        isFinished = true
        try Self.check(handle, archive_write_close(handle), output: output, step: "close")
    }

    private func append(
        _ declared: String,
        filetype: mode_t,
        mode: mode_t,
        modified: Date,
        byteCount: Int64,
        linkTarget: String?,
        progress: ProgressHandler?,
        chunks: () throws -> Data?,
    ) throws {
        guard !isFinished else { throw FormatFailure.damaged("the archive is already finished") }
        guard let path = ArchivePath.validated(declared) else {
            throw FormatFailure.damaged("“\(declared)” is not a name an archive may carry")
        }
        guard let entry = archive_entry_new() else { throw FormatFailure.system(errno: ENOMEM) }
        defer { archive_entry_free(entry) }

        archive_entry_set_pathname_utf8(entry, path)
        archive_entry_set_filetype(entry, UInt32(filetype))
        archive_entry_set_perm(entry, mode & 0o7777)
        archive_entry_set_mtime(entry, Self.unixTime(modified), 0)
        if let linkTarget { archive_entry_set_symlink_utf8(entry, linkTarget) }
        archive_entry_set_size(entry, filetype == S_IFREG ? byteCount : 0)

        try withArchiveLocale {
            try Self.check(handle, archive_write_header(handle, entry), output: output, step: "header")
        }

        var written: Int64 = 0
        while let chunk = try chunks() {
            try chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let put = archive_write_data(handle, base.advanced(by: sent), raw.count - sent)
                    guard put > 0 else {
                        throw output.failure.map { FormatFailure.system(errno: $0) } ?? archiveFailure(handle)
                    }
                    sent += put
                }
            }
            written += Int64(chunk.count)
            try checkCancellation(progress, written, byteCount)
        }
        guard filetype != S_IFREG || written == byteCount else {
            throw FormatFailure.damaged("“\(path)” changed size while it was being archived")
        }
        try Self.check(handle, archive_write_finish_entry(handle), output: output, step: "finish entry")
    }

    private static func unixTime(_ date: Date) -> time_t {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite else { return 0 }
        if seconds >= Double(time_t.max) { return .max }
        if seconds <= Double(time_t.min) { return .min }
        return time_t(seconds)
    }

    private static func check(_ handle: OpaquePointer, _ status: Int32, output: ArchiveOutput? = nil, step: String) throws {
        if let failure = output?.failure {
            throw failure == ENOSPC ? FormatFailure.system(errno: ENOSPC) : FormatFailure.damaged("\(step): errno \(failure)")
        }
        guard status != ARCHIVE_OK, status != ARCHIVE_WARN else { return }
        switch archiveFailure(handle) {
        case let .system(code) where code == ENOSPC: throw FormatFailure.system(errno: ENOSPC)
        case let .damaged(detail): throw FormatFailure.damaged("\(step): \(detail)")
        case let .unsupported(detail): throw FormatFailure.unsupported("\(step): \(detail)")
        case let .system(code): throw FormatFailure.damaged("\(step): errno \(code)")
        case let other: throw other
        }
    }
}

private final class ArchiveOutput {
    let descriptor: Int32
    private(set) var failure: Int32?

    init(descriptor: Int32) { self.descriptor = descriptor }

    func write(_ buffer: UnsafeRawPointer, count: Int) -> Int {
        guard failure == nil else { return -1 }
        do {
            try StorageSpace.requireAvailable(Int64(count), descriptor: descriptor)
            var written = 0
            while written < count {
                let result = Darwin.write(descriptor, buffer.advanced(by: written), count - written)
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw FilaFailure(errno: result == 0 ? ENOSPC : errno) }
                written += result
            }
            return written
        } catch {
            failure = (error as? FilaFailure)?.systemError ?? EIO
            return -1
        }
    }
}
