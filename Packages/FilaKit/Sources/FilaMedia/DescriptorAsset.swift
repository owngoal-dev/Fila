import AVFoundation
import FilaFormats
import Foundation
import UniformTypeIdentifiers

public final class DescriptorAsset {
    public let asset: AVURLAsset
    private let reader: DescriptorResourceLoader

    public init(descriptor: Int32, name: String) {
        var status = stat()
        let byteCount = fstat(descriptor, &status) == 0 ? Int64(status.st_size) : 0
        reader = DescriptorResourceLoader(
            descriptor: descriptor,
            byteCount: byteCount,
            contentType: DescriptorAsset.contentType(descriptor: descriptor, name: name),
        )
        var components = URLComponents()
        components.scheme = DescriptorResourceLoader.scheme
        components.host = "descriptor"
        components.path = "/" + String(descriptor)
        asset = AVURLAsset(url: components.url!)
        asset.resourceLoader.setDelegate(reader, queue: DescriptorResourceLoader.queue)
    }

    public func frame(maxPixelSize: Int) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let at = CMTime(seconds: 1, preferredTimescale: 600)
        // Use callback API instead of async image(at:) (iOS 16+) for iOS 15 compatibility.
        let image = await withCheckedContinuation { continuation in
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: at)]) { _, image, _, _, _ in
                continuation.resume(returning: image)
            }
        }
        withExtendedLifetime(generator) {}
        return image
    }

    private static func contentType(descriptor: Int32, name: String) -> String {
        let suffix = (name as NSString).pathExtension
        if !suffix.isEmpty, let type = UTType(filenameExtension: suffix), type.conforms(to: .audiovisualContent) {
            return type.identifier
        }
        var head = [UInt8](repeating: 0, count: 16)
        guard head.withUnsafeMutableBytes({ pread(descriptor, $0.baseAddress, 16, 0) }) >= 12 else {
            return UTType.audiovisualContent.identifier
        }
        if head[4 ..< 8].elementsEqual("ftyp".utf8) {
            return head[8 ..< 12].elementsEqual("qt  ".utf8) ? UTType.quickTimeMovie.identifier : UTType.mpeg4Movie.identifier
        }
        if head[0 ..< 3].elementsEqual("ID3".utf8) || (head[0] == 0xFF && head[1] & 0xE0 == 0xE0) { return UTType.mp3.identifier }
        if head[0 ..< 4].elementsEqual("RIFF".utf8) { return UTType.wav.identifier }
        if head[0 ..< 4].elementsEqual("FORM".utf8) { return UTType.aiff.identifier }
        if head[0 ..< 4].elementsEqual("caff".utf8) { return "com.apple.coreaudio-format" }
        return UTType.audiovisualContent.identifier
    }
}

private final class DescriptorResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "fila-descriptor"
    static let queue = DispatchQueue(label: "wiki.qaq.fila.media.loader", attributes: .concurrent)
    private static let responseByteCount: Int64 = 8 * 1024 * 1024
    private static let readByteCount: Int64 = 1 * 1024 * 1024

    private let descriptor: Int32
    private let byteCount: Int64
    private let contentType: String

    init(descriptor: Int32, byteCount: Int64, contentType: String) {
        self.descriptor = descriptor
        self.byteCount = byteCount
        self.contentType = contentType
    }

    deinit { close(descriptor) }

    func resourceLoader(_: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let information = request.contentInformationRequest {
            information.contentType = contentType
            information.contentLength = byteCount
            information.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else {
            request.finishLoading()
            return true
        }
        var offset = data.currentOffset
        let asked = data.requestsAllDataToEndOfResource ? byteCount : data.requestedOffset + Int64(data.requestedLength)
        let end = min(byteCount, min(asked, offset + Self.responseByteCount))
        let bufferByteCount: Int64 = min(Self.readByteCount, max(end - offset, 1))
        var buffer = Data(count: Int(bufferByteCount))
        while offset < end, !request.isCancelled {
            let want = Int(min(bufferByteCount, end - offset))
            var got = -1
            var failure: Int32 = EIO
            buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                repeat {
                    got = pread(descriptor, base, want, off_t(offset))
                    failure = errno
                } while got < 0 && failure == EINTR
            }
            if got <= 0 {
                request.finishLoading(with: NSError(domain: NSPOSIXErrorDomain, code: Int(got < 0 ? failure : EIO)))
                return true
            }
            data.respond(with: buffer.prefix(got))
            offset += Int64(got)
        }
        if !request.isCancelled { request.finishLoading() }
        return true
    }
}
