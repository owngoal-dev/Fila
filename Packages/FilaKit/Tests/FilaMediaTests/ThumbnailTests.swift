import CoreGraphics
import FilaFormats
@testable import FilaMedia
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

@Suite("Thumbnails")
struct ThumbnailTests {
    @Test
    func `Executable artwork uses content, not filenames or 0777 permissions`() async throws {
        try await withScratchAsync { directory in
            let file = directory.appendingPathComponent("launchd"), service = ThumbnailService()
            for (index, bytes) in [Data([0xCF, 0xFA, 0xED, 0xFE]), Data([0xCA, 0xFE, 0xBA, 0xBF]), Data("text".utf8)].enumerated() {
                try bytes.write(to: file)
                #expect(chmod(file.path, 0o777) == 0)
                let found = await service.isMachO(path: file.path, modified: Double(index), byteCount: 4) { try openForReading(file) }
                #expect(found == (index < 2))
                #expect(await service.isMachO(path: file.path, modified: Double(index), byteCount: 4) { throw POSIXError(.EACCES) } == found)
            }
        }
    }

    @Test
    func `Image metadata reports dimensions without making a thumbnail`() async throws {
        try await withScratchAsync { directory in
            let file = directory.appendingPathComponent("wide.png")
            try writePNG(width: 900, height: 300, to: file)
            let descriptor = try openForReading(file)
            defer { close(descriptor) }
            let info = try await FileMediaInformation.read(descriptor: descriptor, name: file.lastPathComponent)
            #expect(info.width == 900 && info.height == 300 && info.duration == nil)
        }
    }

    @Test
    func `Background thumbnails do not promote a named image into PDF decoding`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("wallpaper.png")
            try writePDF(to: url)
            let size = try byteCount(of: url), service = ThumbnailService()
            #expect(await service.thumbnail(path: url.path, modified: 1, byteCount: size, open: { try openForReading(url) }) == nil)
            #expect(await service.thumbnail(path: directory.appendingPathComponent("wallpaper.pdf").path, modified: 1, byteCount: size, open: { try openForReading(url) }) != nil)
        }
    }

    @Test
    func `Full image previews downsample an ordinary large image before display`() throws {
        try withScratch { directory in
            let url = directory.appendingPathComponent("wide-preview.png")
            try writePNG(width: 8192, height: 64, to: url)
            let image = try #require(ImagePreview.make(data: Data(contentsOf: url)))
            #expect(image.width == 4096 && image.height == 32)
        }
    }

    @Test
    func `An image over the pixel ceiling says it is too large, not unsupported`() throws {
        try withScratch { directory in
            let url = directory.appendingPathComponent("panorama.png")
            try writePNG(width: 32769, height: 2, to: url)
            let data = try Data(contentsOf: url)
            #expect(throws: ImagePreview.TooLarge(width: 32769, height: 2)) { try ImagePreview.decode(data: data) }
            #expect(ImagePreview.make(data: data) == nil)
        }
        #expect(try ImagePreview.decode(data: Data("not a picture".utf8)) == nil)
        #expect(try #require(ImagePreview.TooLarge(width: 32769, height: 2).errorDescription).contains("too large to preview"))
    }

    @Test
    func `An image thumbnail comes back inside the pixel bound`() throws {
        try withScratch { directory in
            let url = directory.appendingPathComponent("wide.png")
            try writePNG(width: 900, height: 300, to: url)
            try withDescriptor(reading: url) { descriptor in
                let thumbnail = try #require(try DescriptorImage.thumbnail(descriptor: descriptor, byteCount: byteCount(of: url), maxPixelSize: 64))
                #expect(max(thumbnail.width, thumbnail.height) == 64 && thumbnail.height < thumbnail.width)
            }
        }
    }

    @Test
    func `The provider outlives the caller's descriptor, because it dups`() throws {
        try withScratch { directory in
            let url = directory.appendingPathComponent("closed.png")
            try writePNG(width: 200, height: 200, to: url)
            let descriptor = try openForReading(url)
            let image = try DescriptorImage.thumbnail(descriptor: descriptor, byteCount: byteCount(of: url), maxPixelSize: 32)
            close(descriptor)
            #expect(image != nil)
        }
    }

    @Test
    func `A PDF's first page renders, on white rather than on nothing`() throws {
        try withScratch { directory in
            let url = directory.appendingPathComponent("one.pdf")
            try writePDF(to: url)
            try withDescriptor(reading: url) { descriptor in
                let image = try #require(try DescriptorImage.firstPage(descriptor: descriptor, byteCount: byteCount(of: url), maxPixelSize: 48))
                #expect(max(image.width, image.height) == 48)
            }
        }
    }

    @Test
    func `Something that is not a picture fails to nil rather than to an error`() throws {
        try withScratch { directory in
            let url = directory.appendingPathComponent("notes.txt")
            try Data("just words".utf8).write(to: url)
            try withDescriptor(reading: url) {
                let image = try DescriptorImage.thumbnail(descriptor: $0, byteCount: 10, maxPixelSize: 64)
                #expect(image == nil)
            }
        }
    }

    @Test
    func `The service caches on path, time and size together`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("cached.png")
            try writePNG(width: 120, height: 120, to: url)
            let size = try byteCount(of: url), service = ThumbnailService(), opens = Counter()
            func generate(modified: Double) async -> CGImage? {
                await service.thumbnail(path: url.path, modified: modified, byteCount: size, maxPixelSize: 32) {
                    await opens.bump(); return try openForReading(url)
                }
            }
            #expect(await generate(modified: 1) != nil)
            #expect(await generate(modified: 1) != nil)
            #expect(await opens.value == 1)
            #expect(await generate(modified: 2) != nil)
            #expect(await opens.value == 2)
        }
    }

    @Test
    func `A rotated page is drawn upright, not on its side`() throws {
        try withScratch { directory in
            let upright = directory.appendingPathComponent("upright.pdf"), sideways = directory.appendingPathComponent("sideways.pdf")
            try writePDF(to: upright, rotate: 0); try writePDF(to: sideways, rotate: 90)
            func render(_ url: URL) throws -> (width: Int, height: Int) {
                try withDescriptor(reading: url) { descriptor in
                    let image = try #require(try DescriptorImage.firstPage(descriptor: descriptor, byteCount: byteCount(of: url), maxPixelSize: 64))
                    return (image.width, image.height)
                }
            }
            let flat = try render(upright), turned = try render(sideways)
            #expect(flat.width > flat.height && turned.height > turned.width)
        }
    }

    @Test
    func `A daemon that has not started yet is not remembered as a failure`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("later.png")
            try writePNG(width: 120, height: 120, to: url)
            let size = try byteCount(of: url), service = ThumbnailService(), attempts = Counter()
            struct NotUpYet: Error {}
            #expect(await service.thumbnail(path: url.path, modified: 1, byteCount: size, open: { await attempts.bump(); throw NotUpYet() }) == nil)
            #expect(await service.thumbnail(path: url.path, modified: 1, byteCount: size, open: { await attempts.bump(); return try openForReading(url) }) != nil)
            #expect(await attempts.value == 2)
        }
    }

    @Test
    func `A failed read is not remembered as a file with no picture`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("busy.png")
            try writePNG(width: 120, height: 120, to: url)
            let size = try byteCount(of: url), service = ThumbnailService()
            #expect(await service.thumbnail(path: url.path, modified: 1, byteCount: size, open: { try openForWriting(url) }) == nil)
            #expect(await service.thumbnail(path: url.path, modified: 1, byteCount: size, open: { try openForReading(url) }) != nil)
        }
    }

    @Test
    func `A provider whose reads fail throws rather than drawing nothing`() throws {
        try withScratch { directory in
            let picture = directory.appendingPathComponent("busy.png"), document = directory.appendingPathComponent("busy.pdf")
            try writePNG(width: 120, height: 120, to: picture); try writePDF(to: document)
            let picFd = try openForWriting(picture), docFd = try openForWriting(document)
            defer { close(picFd); close(docFd) }
            #expect(throws: POSIXError.self) { try DescriptorImage.thumbnail(descriptor: picFd, byteCount: byteCount(of: picture), maxPixelSize: 32) }
            #expect(throws: POSIXError.self) { try DescriptorImage.firstPage(descriptor: docFd, byteCount: byteCount(of: document), maxPixelSize: 32) }
        }
    }

    @Test(arguments: [(false, false), (true, false), (false, true)])
    func `A page whose images declare too much raster is not drawn`(throughForm: Bool, inherited: Bool) throws {
        try withScratch { directory in
            func render(width: Int, height: Int) throws -> CGImage? {
                let url = directory.appendingPathComponent("page-\(width).pdf")
                try writeImagePDF(to: url, width: width, height: height, throughForm: throughForm, inherited: inherited)
                return try withDescriptor(reading: url) { try DescriptorImage.firstPage(descriptor: $0, byteCount: byteCount(of: url), maxPixelSize: 64) }
            }
            let small = try render(width: 64, height: 64)
            let large = try render(width: 9000, height: 9000)
            #expect(small != nil)
            #expect(large == nil)
        }
    }

    @Test
    func `A file that produces nothing is not re-opened on every pass`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("notes.txt")
            try Data("just words".utf8).write(to: url)
            let service = ThumbnailService(), opens = Counter()
            for _ in 0 ..< 3 {
                #expect(await service.thumbnail(path: url.path, modified: 1, byteCount: 10, open: { await opens.bump(); return try openForReading(url) }) == nil)
            }
            #expect(await opens.value == 1)
        }
    }

    @Test(.enabled(if: getuid() != 0))
    func `QuickLook is never asked for a path this process cannot read`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("private.txt")
            try Data("root only".utf8).write(to: url)
            let service = ThumbnailService()
            #expect(chmod(url.path, 0) == 0)
            #expect(await service.quickLookThumbnail(path: url.path, modified: 1, byteCount: 9, workspace: { directory }, open: { try openForReading(url) }) == nil)
            #expect(chmod(url.path, 0o644) == 0)
            #expect(await service.quickLookThumbnail(
                path: url.path, modified: 1, byteCount: 9,
                workspace: { throw OpenFailed(path: "readable", code: 0) }, open: { throw OpenFailed(path: "readable", code: 0) },
            ) != nil)
        }
    }

    @Test(.enabled(if: getuid() != 0))
    func `An unreadable file is staged through its descriptor and the copy removed`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("private.txt")
            try Data("root only\nsecond line".utf8).write(to: url)
            let size = try byteCount(of: url), descriptor = try openForReading(url)
            defer { close(descriptor) }
            #expect(chmod(url.path, 0) == 0)
            let workspace = directory.appendingPathComponent("stage")
            let image = try #require(await ThumbnailService().quickLookThumbnail(
                path: url.path, modified: 1, byteCount: size, square: true,
                workspace: { try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false); return workspace },
                open: { dup(descriptor) },
            ))
            #expect(image.width == image.height && !FileManager.default.fileExists(atPath: workspace.path))
        }
    }

    @Test
    func `A cell's thumbnail is square; a preview's is whole`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("wide.png")
            try writePNG(width: 900, height: 300, to: url)
            let size = try byteCount(of: url), service = ThumbnailService()
            let square = try #require(await service.thumbnail(path: url.path, modified: 1, byteCount: size, maxPixelSize: 90, square: true, open: { try openForReading(url) }))
            #expect(square.width == square.height)
            let whole = try #require(await service.thumbnail(path: url.path, modified: 1, byteCount: size, maxPixelSize: 90, open: { try openForReading(url) }))
            #expect(whole.width == 90 && whole.height == 30)
        }
    }

    @Test
    func `A cancelled row opens nothing`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("scrolled.png")
            try writePNG(width: 120, height: 120, to: url)
            let size = try byteCount(of: url), service = ThumbnailService(), opens = Counter()
            let task = Task { await service.thumbnail(path: url.path, modified: 1, byteCount: size, open: { await opens.bump(); return try openForReading(url) }) }
            task.cancel()
            #expect(await task.value == nil)
            #expect(await opens.value == 0)
        }
    }

    @Test
    func `Never more than the bound in flight at once`() async throws {
        try await withScratchAsync { directory in
            let url = directory.appendingPathComponent("crowd.png")
            try writePNG(width: 400, height: 400, to: url)
            let size = try byteCount(of: url), service = ThumbnailService(), peak = Peak()
            await withTaskGroup(of: Void.self) { group in
                for index in 0 ..< 40 {
                    group.addTask {
                        _ = await service.thumbnail(path: url.path, modified: Double(index), byteCount: size, maxPixelSize: 64) {
                            await peak.observe(service.activeCount); return try openForReading(url)
                        }
                    }
                }
            }
            let highest = await peak.highest
            #expect(highest <= ThumbnailService.concurrencyLimit && highest > 0)
        }
    }
}

private actor Counter {
    private(set) var value = 0
    func bump() { value += 1 }
}

private actor Peak {
    private(set) var highest = 0
    func observe(_ count: Int) { highest = max(highest, count) }
}

private func byteCount(of url: URL) throws -> Int64 {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
}

private func writePNG(width: Int, height: Int, to url: URL) throws {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw FixtureFailed() }
}

struct FixtureFailed: Error {}

private func openForWriting(_ url: URL) throws -> Int32 {
    let descriptor = open(url.path, O_WRONLY)
    guard descriptor >= 0 else { throw OpenFailed(path: url.path, code: errno) }
    return descriptor
}

private func writeImagePDF(to url: URL, width: Int, height: Int, throughForm: Bool, inherited: Bool) throws {
    func stream(_ body: Data, _ dict: String) -> Data {
        Data("<< \(dict) /Length \(body.count) >>\nstream\n".utf8) + body + Data("\nendstream".utf8)
    }
    let resources = throughForm ? "<< /XObject << /F 5 0 R >> >>" : "<< /XObject << /I 6 0 R >> >>"
    let objects = [
        Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
        Data("<< /Type /Pages /Kids [3 0 R] /Count 1\(inherited ? " /Resources \(resources)" : "") >>".utf8),
        Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100]\(inherited ? "" : " /Resources \(resources)") /Contents 4 0 R >>".utf8),
        stream(Data("q 200 0 0 100 0 0 cm /\(throughForm ? "F" : "I") Do Q".utf8), ""),
        stream(Data("/I Do".utf8), "/Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources << /XObject << /I 6 0 R >> >>"),
        stream(Data(repeating: 0x80, count: min(width * height, 4096)), "/Type /XObject /Subtype /Image /Width \(width) /Height \(height) /ColorSpace /DeviceGray /BitsPerComponent 8"),
    ]
    var pdf = Data("%PDF-1.4\n".utf8), offsets: [Int] = []
    for (index, object) in objects.enumerated() {
        offsets.append(pdf.count)
        pdf += Data("\(index + 1) 0 obj\n".utf8) + object + Data("\nendobj\n".utf8)
    }
    let table = pdf.count
    pdf += Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8)
    for offset in offsets { pdf += Data(String(format: "%010d 00000 n \n", offset).utf8) }
    pdf += Data("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(table)\n%%EOF\n".utf8)
    try pdf.write(to: url)
}

private func writePDF(to url: URL, rotate: Int = 0) throws {
    var box = CGRect(x: 0, y: 0, width: 200, height: 100)
    let context = CGContext(url as CFURL, mediaBox: &box, nil)!
    context.beginPDFPage(nil); context.setFillColor(gray: 0, alpha: 1); context.fill(CGRect(x: 10, y: 10, width: 60, height: 40))
    context.endPDFPage(); context.closePDF()
    guard rotate != 0 else { return }
    guard let document = PDFDocument(url: url), let page = document.page(at: 0) else { throw FixtureFailed() }
    page.rotation = rotate
    guard document.write(to: url) else { throw FixtureFailed() }
}
