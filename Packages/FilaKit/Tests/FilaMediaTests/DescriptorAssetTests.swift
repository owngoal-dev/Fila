import AVFoundation
import CoreVideo
@testable import FilaMedia
import Foundation
import Testing

@Suite("Descriptor-backed assets")
struct DescriptorAssetTests {
    @Test
    func `Video properties include duration, display dimensions and frame rate`() async throws {
        try await withScratchAsync { directory in
            let file = directory.appendingPathComponent("clip.mov")
            try await writeMovie(to: file, frames: 30)
            let descriptor = try openForReading(file)
            defer { close(descriptor) }
            let info = try await FileMediaInformation.read(descriptor: descriptor, name: file.lastPathComponent)
            #expect(info.width == 160 && info.height == 120)
            #expect(try #require(info.duration) > 0.9 && abs(#require(info.frameRate) - 30) < 0.1)
        }
    }

    @Test
    func `Audio properties report duration without inventing video dimensions`() async throws {
        try await withScratchAsync { directory in
            let file = directory.appendingPathComponent("tone.wav")
            var data = Data()
            func le<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            data += Data("RIFF".utf8); le(16036 as UInt32); data += Data("WAVEfmt ".utf8); le(16 as UInt32)
            le(1 as UInt16); le(1 as UInt16); le(8000 as UInt32); le(16000 as UInt32); le(2 as UInt16); le(16 as UInt16)
            data += Data("data".utf8); le(16000 as UInt32); data += Data(count: 16000)
            try data.write(to: file)
            let descriptor = try openForReading(file)
            defer { close(descriptor) }
            let info = try await FileMediaInformation.read(descriptor: descriptor, name: file.lastPathComponent)
            #expect(try abs(#require(info.duration) - 1) < 0.01)
            #expect(info.width == nil && info.height == nil && info.frameRate == nil)
        }
    }

    @Test
    func `A movie plays through a descriptor, with nothing copied anywhere`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("clip.mov")
            try await writeMovie(to: url, frames: 30)
            let media = try DescriptorAsset(descriptor: openForReading(url), name: url.lastPathComponent)
            let duration = try await media.asset.load(.duration)
            let tracks = try await media.asset.load(.tracks)
            #expect(CMTimeGetSeconds(duration) > 0.5 && tracks.count == 1)
        }
    }

    @Test
    func `Every sample survives the round trip, not just the header`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("clip.mov")
            try await writeMovie(to: url, frames: 30)
            func sampleCount(of asset: AVAsset) async throws -> Int {
                let track = try #require(try await asset.load(.tracks).first)
                let reader = try AVAssetReader(asset: asset)
                reader.add(AVAssetReaderTrackOutput(track: track, outputSettings: nil))
                reader.startReading()
                var count = 0
                while reader.outputs[0].copyNextSampleBuffer() != nil { count += 1 }
                #expect(reader.status == .completed)
                return count
            }
            let media = try DescriptorAsset(descriptor: openForReading(url), name: url.lastPathComponent)
            let throughDescriptor = try await sampleCount(of: media.asset)
            let throughPath = try await sampleCount(of: AVURLAsset(url: url))
            #expect(throughDescriptor == throughPath && throughDescriptor > 0)
        }
    }

    @Test
    func `A frame comes back for video and never for audio`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("clip.mov")
            try await writeMovie(to: url, frames: 30)
            let media = try DescriptorAsset(descriptor: openForReading(url), name: url.lastPathComponent)
            let frame = try #require(await media.frame(maxPixelSize: 48))
            #expect(max(frame.width, frame.height) <= 48)

            let empty = directory.appendingPathComponent("silence.m4a")
            try Data(repeating: 0, count: 4096).write(to: empty)
            let broken = try DescriptorAsset(descriptor: openForReading(empty), name: empty.lastPathComponent)
            #expect(await broken.frame(maxPixelSize: 48) == nil)
        }
    }

    @Test
    func `A video thumbnail needs the extension, because detection has no media signature`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("clip.mov")
            try await writeMovie(to: url, frames: 20)
            let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)
            let service = ThumbnailService()
            #expect(await service.thumbnail(path: url.path, modified: 1, byteCount: size.int64Value, maxPixelSize: 48, open: { try openForReading(url) }) != nil)

            let anonymous = directory.appendingPathComponent("recording")
            try FileManager.default.copyItem(at: url, to: anonymous)
            #expect(await service.thumbnail(path: anonymous.path, modified: 1, byteCount: size.int64Value, maxPixelSize: 48, open: { try openForReading(anonymous) }) == nil)
        }
    }

    @Test
    func `An extensionless movie is still recognised, by its container`() async throws {
        try await withScratchAsync { directory in
            let named = directory.appendingPathComponent("clip.mov"), anonymous = directory.appendingPathComponent("recording")
            try await writeMovie(to: named, frames: 10)
            try FileManager.default.moveItem(at: named, to: anonymous)
            let media = try DescriptorAsset(descriptor: openForReading(anonymous), name: "recording")
            #expect(try await media.asset.load(.tracks).count == 1)
        }
    }
}

private func writeMovie(to url: URL, frames: Int) async throws {
    let width = 160, height = 120
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)

    for index in 0 ..< frames {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        if let base = CVPixelBufferGetBaseAddress(pixels) { memset(base, Int32(index * 8 % 256), CVPixelBufferGetDataSize(pixels)) }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        while !input.isReadyForMoreMediaData { await Task.yield() }
        adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30))
    }
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else { throw FixtureFailed() }
}
