import CoreGraphics
import Foundation
import ImageIO

enum DescriptorImage {
    static func thumbnail(descriptor: Int32, byteCount: Int64, maxPixelSize: Int) throws -> CGImage? {
        let reads = ReadLog()
        guard let provider = try provider(descriptor: descriptor, byteCount: byteCount, reads: reads) else { return nil }
        let image = thumbnail(of: provider, maxPixelSize: maxPixelSize)
        try reads.check()
        return image
    }

    private static func thumbnail(of provider: CGDataProvider, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithDataProvider(provider, [kCGImageSourceShouldCache: false] as CFDictionary),
              ImagePreview.hasSupportedDimensions(source)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary)
    }

    static func firstPage(descriptor: Int32, byteCount: Int64, maxPixelSize: Int) throws -> CGImage? {
        let reads = ReadLog()
        guard let provider = try provider(descriptor: descriptor, byteCount: byteCount, reads: reads) else { return nil }
        let image = firstPage(of: provider, maxPixelSize: maxPixelSize)
        try reads.check()
        return image
    }

    private static func firstPage(of provider: CGDataProvider, maxPixelSize: Int) -> CGImage? {
        guard let document = CGPDFDocument(provider), let page = document.page(at: 1), PDFRasterBudget.fits(page) else { return nil }
        let box = page.getBoxRect(.cropBox)
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { return nil }
        let rotation = page.rotationAngle % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let scale = CGFloat(maxPixelSize) / max(rotation.width, rotation.height)
        let width = max(1, Int((rotation.width * scale).rounded()))
        let height = max(1, Int((rotation.height * scale).rounded()))
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    static func provider(descriptor: Int32, byteCount: Int64) -> CGDataProvider? {
        try? provider(descriptor: descriptor, byteCount: byteCount, reads: ReadLog())
    }

    private static func provider(descriptor: Int32, byteCount: Int64, reads: ReadLog) throws -> CGDataProvider? {
        guard byteCount > 0 else { return nil }
        let copy = dup(descriptor)
        guard copy >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0,
            getBytePointer: nil,
            releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, position, count in
                guard let info else { return 0 }
                let file = Unmanaged<DescriptorBox>.fromOpaque(info).takeUnretainedValue()
                while true {
                    let got = pread(file.descriptor, buffer, count, off_t(position))
                    if got < 0 {
                        if errno == EINTR { continue }
                        file.reads.recordFailure(errno)
                        return 0
                    }
                    return got
                }
            },
            releaseInfo: { info in
                guard let info else { return }
                Unmanaged<DescriptorBox>.fromOpaque(info).release()
            },
        )
        let box = Unmanaged.passRetained(DescriptorBox(descriptor: copy, reads: reads)).toOpaque()
        guard let provider = CGDataProvider(directInfo: box, size: off_t(byteCount), callbacks: &callbacks) else {
            Unmanaged<DescriptorBox>.fromOpaque(box).release()
            return nil
        }
        return provider
    }
}

private final class DescriptorBox {
    let descriptor: Int32
    let reads: ReadLog
    init(descriptor: Int32, reads: ReadLog) { self.descriptor = descriptor; self.reads = reads }
    deinit { close(descriptor) }
}

private final class ReadLog {
    private let lock = NSLock()
    private var storedFailure: Int32?

    func recordFailure(_ code: Int32) {
        lock.lock(); defer { lock.unlock() }
        if storedFailure == nil { storedFailure = code }
    }

    func check() throws {
        lock.lock(); let failure = storedFailure; lock.unlock()
        if let failure { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
    }
}
