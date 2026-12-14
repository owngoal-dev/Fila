import Foundation

public struct DescriptorReader: Sendable {
    public let descriptor: Int32
    public let byteCount: Int64

    public init(descriptor: Int32) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw FormatFailure.system(errno: errno) }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size >= 0 else { throw FormatFailure.system(errno: EINVAL) }
        self.descriptor = descriptor
        byteCount = Int64(status.st_size)
    }

    public func readUpTo(at offset: Int64, count: Int) throws -> Data {
        guard count > 0, offset >= 0, offset < byteCount else { return Data() }
        let count = min(count, Int(byteCount - offset))
        var buffer = Data(count: count)
        var filled = 0
        while filled < count {
            let got: Int = buffer.withUnsafeMutableBytes { raw in
                pread(descriptor, raw.baseAddress!.advanced(by: filled), count - filled, off_t(offset) + off_t(filled))
            }
            if got < 0 {
                if errno == EINTR { continue }
                throw FormatFailure.system(errno: errno)
            }
            if got == 0 { break }
            filled += got
        }
        buffer.removeSubrange(filled...)
        return buffer
    }

    public func read(at offset: Int64, count: Int) throws -> Data {
        let data = try readUpTo(at: offset, count: count)
        guard data.count == count else { throw FormatFailure.damaged("it is truncated") }
        return data
    }
}

func writeFully(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32, at offset: Int64) throws {
    guard let base = bytes.baseAddress, !bytes.isEmpty else { return }
    var written = 0
    while written < bytes.count {
        let put = pwrite(descriptor, base.advanced(by: written), bytes.count - written, off_t(offset) + off_t(written))
        if put < 0 {
            if errno == EINTR { continue }
            throw FormatFailure.system(errno: errno)
        }
        if put == 0 { throw FormatFailure.system(errno: ENOSPC) }
        written += put
    }
}

extension Data {
    func littleEndian<T: FixedWidthInteger>(at offset: Int) throws -> T { try T(littleEndian: load(at: offset)) }
    func bigEndian<T: FixedWidthInteger>(at offset: Int) throws -> T { try T(bigEndian: load(at: offset)) }

    func integer<T: FixedWidthInteger>(at offset: Int, bigEndian isBigEndian: Bool) throws -> T {
        try isBigEndian ? bigEndian(at: offset) : littleEndian(at: offset)
    }

    private func load<T: FixedWidthInteger>(at offset: Int) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset >= 0, offset <= count - size else { throw FormatFailure.damaged("it is truncated") }
        var value = T.zero
        _ = Swift.withUnsafeMutableBytes(of: &value) { copyBytes(to: $0, from: (startIndex + offset) ..< (startIndex + offset + size)) }
        return value
    }

    func string(at offset: Int, count length: Int) throws -> String {
        guard offset >= 0, offset <= count - length else { throw FormatFailure.damaged("a name inside it is truncated") }
        return String(decoding: self[(startIndex + offset)...].prefix(length).prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}
