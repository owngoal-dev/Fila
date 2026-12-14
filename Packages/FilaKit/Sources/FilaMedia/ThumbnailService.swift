import CoreGraphics
import FilaFormats
import Foundation
#if canImport(QuickLookThumbnailing)
    import QuickLookThumbnailing
    import UniformTypeIdentifiers
#endif

public actor ThumbnailService {
    public static let shared = ThumbnailService()

    static let concurrencyLimit = 4
    static let stagedByteCount: Int64 = 10 * 1024 * 1024

    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let images = NSCache<NSString, CGImage>()
    private let failures = NSCache<NSString, NSNull>()
    private let executableIcons = NSCache<NSString, NSNumber>()

    var activeCount: Int { active }

    public init() {
        images.countLimit = 256
        images.totalCostLimit = 32 * 1024 * 1024
        failures.countLimit = 256
        executableIcons.countLimit = 512
    }

    public func isMachO(
        path: String, modified: Double, byteCount: Int64, cacheResult: Bool = true,
        open: @escaping @Sendable () async throws -> Int32,
    ) async -> Bool {
        guard byteCount >= 4, !Task.isCancelled else { return false }
        let key = "\(path)@\(modified.bitPattern)@\(byteCount)" as NSString
        if cacheResult, let hit = executableIcons.object(forKey: key) { return hit.boolValue }
        await acquire()
        defer { release() }
        guard !Task.isCancelled else { return false }
        if cacheResult, let hit = executableIcons.object(forKey: key) { return hit.boolValue }
        guard let descriptor = try? await open(), descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return false }
        var head = Data(count: 4)
        let count = head.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, 4, 0) }
        guard count == 4 else { return false }
        let result = FileFormat.detect(head: head, name: "") == .machO
        if cacheResult { executableIcons.setObject(NSNumber(value: result), forKey: key) }
        return result
    }

    public func thumbnail(
        path: String, modified: Double, byteCount: Int64, maxPixelSize: Int = 160, square: Bool = false,
        open: @escaping @Sendable () async throws -> Int32,
    ) async -> CGImage? {
        guard byteCount > 0, maxPixelSize > 0, maxPixelSize <= 512 else { return nil }
        let key = "\(path)@\(modified.bitPattern)@\(byteCount)@\(maxPixelSize)\(square ? "@square" : "")" as NSString
        return await generate(key) {
            let descriptor = try await open()
            guard descriptor >= 0 else { throw POSIXError(.EBADF) }
            defer { close(descriptor) }
            let name = (path as NSString).lastPathComponent
            guard case let (image, anchor)? = try await render(descriptor: descriptor, name: name, maxPixelSize: maxPixelSize) else {
                return nil
            }
            return square ? SquareImage.make(image, anchor: anchor, maxSide: maxPixelSize) : image
        }
    }

    public func quickLookThumbnail(
        path: String, modified: Double, byteCount: Int64, maxPixelSize: Int = 160, square: Bool = false,
        workspace: @escaping @Sendable () async throws -> URL,
        open: @escaping @Sendable () async throws -> Int32,
    ) async -> CGImage? {
        #if canImport(QuickLookThumbnailing)
            guard byteCount > 0, byteCount <= PreviewLimits.fileByteCount, maxPixelSize > 0, maxPixelSize <= 512 else { return nil }
            let key = "ql:\(path)@\(modified.bitPattern)@\(byteCount)@\(maxPixelSize)\(square ? "@square" : "")" as NSString
            return await generate(key) {
                let page: CGImage?
                if access(path, R_OK) == 0 {
                    page = await Self.quickLook(URL(fileURLWithPath: path), maxPixelSize: maxPixelSize, types: .thumbnail)
                } else {
                    guard byteCount <= Self.stagedByteCount else { throw POSIXError(.EFBIG) }
                    let descriptor = try await open()
                    guard descriptor >= 0 else { throw POSIXError(.EBADF) }
                    defer { close(descriptor) }
                    let directory = try await workspace()
                    defer { try? FileManager.default.removeItem(at: directory) }
                    let copy = directory.appendingPathComponent((path as NSString).lastPathComponent)
                    try await Task.detached(priority: .utility) {
                        try Self.copy(descriptor, to: copy, limit: Self.stagedByteCount)
                    }.value
                    try Task.checkCancellation()
                    page = await Self.quickLook(copy, maxPixelSize: maxPixelSize, types: .thumbnail)
                }
                guard let page else { return nil }
                return square ? SquareImage.make(page, anchor: .top, maxSide: maxPixelSize) : page
            }
        #else
            return nil
        #endif
    }

    public func quickLookIcon(path: String, maxPixelSize: Int) async -> CGImage? {
        #if canImport(QuickLookThumbnailing)
            guard maxPixelSize > 0, maxPixelSize <= 1024 else { return nil }
            let key = "icon:\(path)@\(maxPixelSize)" as NSString
            return await generate(key) {
                let icon = await Self.quickLook(URL(fileURLWithPath: path), maxPixelSize: maxPixelSize, types: .icon)
                return icon.flatMap { SquareImage.fit($0, maxSide: maxPixelSize) }
            }
        #else
            return nil
        #endif
    }

    #if canImport(QuickLookThumbnailing)
        private static func quickLook(_ url: URL, maxPixelSize: Int, types: QLThumbnailGenerator.Request.RepresentationTypes) async -> CGImage? {
            await Task.detached(priority: .utility) {
                let request = QLThumbnailGenerator.Request(
                    fileAt: url, size: CGSize(width: maxPixelSize, height: maxPixelSize), scale: 1, representationTypes: types,
                )
                return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
            }.value
        }
    #endif

    private static func copy(_ descriptor: Int32, to target: URL, limit: Int64) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard status.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        guard Int64(status.st_size) <= limit else { throw POSIXError(.EFBIG) }
        let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(output) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var offset: off_t = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, offset) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard count > 0 else { return }
            offset += off_t(count)
            guard Int64(offset) <= limit else { throw POSIXError(.EFBIG) }
            var written = 0
            while written < count {
                let result = buffer.withUnsafeBytes { write(output, $0.baseAddress! + written, count - written) }
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                written += result
            }
        }
    }

    private func generate(_ key: NSString, _ make: () async throws -> CGImage?) async -> CGImage? {
        if let hit = images.object(forKey: key) { return hit }
        if failures.object(forKey: key) != nil { return nil }
        guard !Task.isCancelled else { return nil }
        await acquire()
        defer { release() }
        guard !Task.isCancelled else { return nil }
        let made: CGImage?
        do { made = try await make() } catch { return nil }
        guard let image = made else {
            failures.setObject(NSNull(), forKey: key)
            return nil
        }
        guard !Task.isCancelled else { return nil }
        images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    private func render(descriptor: Int32, name: String, maxPixelSize: Int) async throws -> (CGImage, SquareImage.Anchor)? {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size > 0 else { return nil }
        let byteCount = Int64(status.st_size)
        guard byteCount <= PreviewLimits.fileByteCount else { return nil }
        var head = Data(count: FileFormat.detectionByteCount)
        let read = head.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, FileFormat.detectionByteCount, 0) }
        guard read >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard read > 0 else { throw POSIXError(.EAGAIN) }
        let detected = FileFormat.detect(head: head.prefix(read), name: name)
        guard FileFormat.detect(head: Data(), name: name) == detected else { return nil }
        switch detected {
        case .image:
            return try await Task.detached(priority: .utility) {
                try DescriptorImage.thumbnail(descriptor: descriptor, byteCount: byteCount, maxPixelSize: maxPixelSize)
            }.value.map { ($0, .center) }
        case .pdf:
            return try await Task.detached(priority: .utility) {
                try DescriptorImage.firstPage(descriptor: descriptor, byteCount: byteCount, maxPixelSize: maxPixelSize)
            }.value.map { ($0, .top) }
        case .video:
            let copy = dup(descriptor)
            guard copy >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return await DescriptorAsset(descriptor: copy, name: name).frame(maxPixelSize: maxPixelSize).map { ($0, .center) }
        default:
            return nil
        }
    }

    private func acquire() async {
        guard active >= Self.concurrencyLimit else { active += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { active -= 1 } else { waiting.removeFirst().resume() }
    }
}
