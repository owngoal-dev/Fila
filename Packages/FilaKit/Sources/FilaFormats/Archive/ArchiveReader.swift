import ArchiveKit
import FilaFileOps
import FilaProtocol
import Foundation

public final class ArchiveReader: @unchecked Sendable {
    public static let maximumEntryCount = 50000
    public static let maximumListingByteCount = 16 * 1024 * 1024

    private let handle: OpaquePointer
    private let source: ArchiveSource
    private let sourceName: String?
    private var current: OpaquePointer?
    private var isFinished = false
    private var hasInspectedFormat = false

    public convenience init(
        descriptor: Int32,
        name: String? = nil,
        password: String? = nil,
        streaming: Bool = false,
    ) throws {
        let source = try ArchiveSource(descriptor: descriptor)
        guard let handle = archive_read_new() else { throw FormatFailure.system(errno: ENOMEM) }
        if let password, !password.isEmpty { archive_read_add_passphrase(handle, password) }

        archive_read_support_filter_all(handle)
        archive_read_support_format_all(handle)
        // Raw must be added after format_all so real formats outbid it; catches bare .gz/.xz files.
        archive_read_support_format_raw(handle)

        archive_read_set_callback_data(handle, Unmanaged.passUnretained(source).toOpaque())
        archive_read_set_read_callback(handle) { _, clientData, buffer in
            guard let clientData, let buffer else { return -1 }
            return Unmanaged<ArchiveSource>.fromOpaque(clientData).takeUnretainedValue().fill(buffer)
        }
        if !streaming {
            archive_read_set_seek_callback(handle) { _, clientData, offset, whence in
                guard let clientData else { return Int64(ARCHIVE_FATAL) }
                return Unmanaged<ArchiveSource>.fromOpaque(clientData).takeUnretainedValue().seek(to: offset, whence: whence)
            }
        }
        archive_read_set_skip_callback(handle) { _, clientData, request in
            guard let clientData else { return 0 }
            return Unmanaged<ArchiveSource>.fromOpaque(clientData).takeUnretainedValue().skip(request)
        }

        do {
            guard try withArchiveLocale({ archive_read_open1(handle) }) == ARCHIVE_OK else {
                throw archiveFailure(handle)
            }
        } catch {
            archive_read_free(handle)
            throw error
        }
        self.init(handle: handle, source: source, name: name)
    }

    private init(handle: OpaquePointer, source: ArchiveSource, name: String?) {
        self.handle = handle
        self.source = source
        sourceName = name
    }

    deinit { archive_read_free(handle) }

    public func next() throws -> ArchiveEntry? {
        try withArchiveLocale {
            guard !isFinished else { return nil }
            var entry: OpaquePointer?
            let status = archive_read_next_header(handle, &entry)
            if status == ARCHIVE_EOF {
                isFinished = true
                current = nil
                return nil
            }
            try check(status)
            guard let entry else { isFinished = true; return nil }
            try refuseABareRawMember()
            current = entry
            return makeEntry(entry)
        }
    }

    private func refuseABareRawMember() throws {
        guard !hasInspectedFormat else { return }
        hasInspectedFormat = true
        // filter_count == 1 means no decompression filter wrapped a raw file.
        guard archive_format(handle) == ARCHIVE_FORMAT_RAW, archive_filter_count(handle) <= 1 else { return }
        isFinished = true
        current = nil
        throw FormatFailure.notRecognised
    }

    public func read(
        progress: ProgressHandler? = nil,
        into sink: (_ offset: Int64, _ bytes: UnsafeRawBufferPointer) throws -> Void,
    ) throws {
        guard current != nil else { throw FormatFailure.damaged("its contents could not be read") }
        let total = currentByteCount ?? 0
        var done: Int64 = 0
        while true {
            var buffer: UnsafeRawPointer?
            var count = 0
            var offset: Int64 = 0
            let status = archive_read_data_block(handle, &buffer, &count, &offset)
            if status == ARCHIVE_EOF { break }
            guard status == ARCHIVE_OK else { throw archiveFailure(handle) }
            if let buffer, count > 0 {
                try sink(offset, UnsafeRawBufferPointer(start: buffer, count: count))
                done += Int64(count)
            }
            try checkCancellation(progress, done, total)
        }
    }

    @discardableResult
    public func read(
        into destination: Int32,
        maximumByteCount: Int64 = .max,
        progress: ProgressHandler? = nil,
    ) throws -> Int64 {
        if let size = currentByteCount, size > maximumByteCount {
            throw FormatFailure.tooLarge(byteCount: size, limit: maximumByteCount)
        }
        try StorageSpace.requireAvailable(descriptor: destination)
        var end: Int64 = 0
        try read(progress: progress) { offset, bytes in
            guard offset >= 0, offset <= maximumByteCount, Int64(bytes.count) <= maximumByteCount - offset else {
                throw FormatFailure.tooLarge(byteCount: .max, limit: maximumByteCount)
            }
            try StorageSpace.requireAvailable(Int64(bytes.count), descriptor: destination)
            try writeFully(bytes, to: destination, at: offset)
            end = max(end, offset + Int64(bytes.count))
        }
        if let size = currentByteCount, size > end {
            guard ftruncate(destination, off_t(size)) == 0 else { throw FormatFailure.system(errno: errno) }
            end = size
        }
        return end
    }

    public func data(maximumByteCount: Int64 = 16 * 1024 * 1024) throws -> Data {
        if let size = currentByteCount, size > maximumByteCount {
            throw FormatFailure.tooLarge(byteCount: size, limit: maximumByteCount)
        }
        var data = Data()
        if let size = currentByteCount { data.reserveCapacity(Int(size)) }
        try read { offset, bytes in
            guard offset >= 0, offset <= maximumByteCount, Int64(bytes.count) <= maximumByteCount - offset else {
                throw FormatFailure.tooLarge(byteCount: .max, limit: maximumByteCount)
            }
            let end = Int(offset) + bytes.count
            if end > data.count { data.append(Data(count: end - data.count)) }
            data.replaceSubrange(Int(offset) ..< end, with: bytes)
        }
        return data
    }

    public static func list(
        descriptor: Int32,
        name: String? = nil,
        progress: ProgressHandler? = nil,
    ) throws -> [ArchiveEntry] {
        let reader = try ArchiveReader(descriptor: descriptor, name: name)
        var entries: [ArchiveEntry] = []
        var remainingBytes = maximumListingByteCount
        while entries.count < maximumEntryCount, let entry = try reader.next() {
            let bytes = entry.declaredPath.utf8.count
                + (entry.linkTarget?.utf8.count ?? 0)
                + (entry.hardLinkTarget?.utf8.count ?? 0)
            guard bytes <= remainingBytes else {
                throw FormatFailure.tooLarge(byteCount: Int64(maximumListingByteCount) + 1, limit: Int64(maximumListingByteCount))
            }
            remainingBytes -= bytes
            entries.append(entry)
            try checkCancellation(progress, Int64(entries.count), 0)
        }
        return entries
    }

    private var currentByteCount: Int64? {
        guard let current, archive_entry_size_is_set(current) != 0 else { return nil }
        let size = archive_entry_size(current)
        return size >= 0 ? size : nil
    }

    private func makeEntry(_ entry: OpaquePointer) -> ArchiveEntry {
        let isRaw = archive_format(handle) == ARCHIVE_FORMAT_RAW
        let declared = isRaw
            ? Self.strippingCompressionSuffix(sourceName ?? Self.string(archive_entry_pathname(entry)) ?? "data")
            : (Self.pathname(entry) ?? "")
        var kind = isRaw ? .regular : FileKind(modeBits: mode_t(archive_entry_filetype(entry)))
        if kind == .unknown { kind = declared.hasSuffix("/") ? .directory : .regular }
        var permissions = mode_t(archive_entry_perm(entry)) & 0o7777
        if permissions == 0 { permissions = kind == .directory ? 0o755 : 0o644 }

        return ArchiveEntry(
            declaredPath: declared,
            kind: kind,
            byteCount: currentByteCount,
            mode: Self.typeBits(kind) | permissions,
            modified: archive_entry_mtime_is_set(entry) != 0 ? Date(timeIntervalSince1970: Double(archive_entry_mtime(entry))) : nil,
            linkTarget: Self.string(archive_entry_symlink_utf8(entry)) ?? Self.string(archive_entry_symlink(entry)),
            hardLinkTarget: Self.string(archive_entry_hardlink_utf8(entry)) ?? Self.string(archive_entry_hardlink(entry)),
            isEncrypted: archive_entry_is_data_encrypted(entry) != 0,
        )
    }

    private static func typeBits(_ kind: FileKind) -> mode_t {
        switch kind {
        case .directory: S_IFDIR
        case .symbolicLink: S_IFLNK
        case .fifo: S_IFIFO
        case .socket: S_IFSOCK
        case .blockDevice: S_IFBLK
        case .characterDevice: S_IFCHR
        case .regular, .unknown: S_IFREG
        }
    }

    private static func pathname(_ entry: OpaquePointer) -> String? {
        if let utf8 = string(archive_entry_pathname_utf8(entry)) { return utf8 }
        guard let raw = archive_entry_pathname(entry) else { return nil }
        return String(decoding: Data(bytes: raw, count: strlen(raw)), as: UTF8.self)
    }

    private static func string(_ pointer: UnsafePointer<CChar>?) -> String? {
        pointer.flatMap { String(validatingUTF8: $0) }
    }

    private static func strippingCompressionSuffix(_ name: String) -> String {
        let lowered = name.lowercased()
        for suffix in [".gz", ".bz2", ".xz", ".lzma", ".zst", ".lz4", ".Z"]
            where lowered.hasSuffix(suffix.lowercased())
        {
            return String(name.dropLast(suffix.count))
        }
        return name
    }

    private func check(_ status: Int32) throws {
        guard status != ARCHIVE_OK, status != ARCHIVE_WARN else { return }
        throw archiveFailure(handle)
    }
}

// Reads via pread(2) so the shared file descriptor offset is never mutated.
private final class ArchiveSource {
    private let descriptor: Int32
    private let byteCount: Int64
    private let buffer: UnsafeMutableRawPointer
    private var offset: Int64 = 0

    init(descriptor: Int32) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw FormatFailure.system(errno: errno) }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size >= 0 else { throw FormatFailure.system(errno: EINVAL) }
        self.descriptor = descriptor
        byteCount = Int64(status.st_size)
        buffer = .allocate(byteCount: chunkByteCount, alignment: MemoryLayout<UInt64>.alignment)
    }

    deinit { buffer.deallocate() }

    func fill(_ destination: UnsafeMutablePointer<UnsafeRawPointer?>) -> Int {
        while true {
            let got = pread(descriptor, buffer, chunkByteCount, off_t(offset))
            if got < 0 {
                if errno == EINTR { continue }
                return -1
            }
            destination.pointee = UnsafeRawPointer(buffer)
            offset += Int64(got)
            return got
        }
    }

    func seek(to target: Int64, whence: Int32) -> Int64 {
        let base: Int64 = switch whence {
        case SEEK_SET: 0
        case SEEK_CUR: offset
        case SEEK_END: byteCount
        default: -1
        }
        guard base >= 0 else { return Int64(ARCHIVE_FATAL) }
        let (destination, overflowed) = base.addingReportingOverflow(target)
        guard !overflowed, destination >= 0 else { return Int64(ARCHIVE_FATAL) }
        offset = destination
        return offset
    }

    func skip(_ request: Int64) -> Int64 {
        guard request > 0 else { return 0 }
        let skipped = min(request, max(0, byteCount - offset))
        offset += skipped
        return skipped
    }
}
