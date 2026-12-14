import CoreGraphics
@testable import FilaMedia
import Testing

@Suite("Square pictures")
struct SquareImageTests {
    private static let bands: [(red: CGFloat, green: CGFloat, blue: CGFloat)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1)]

    @Test(arguments: [SquareImage.Anchor.top, .center])
    func `A portrait picture is cut at its anchor: a page's top, a photo's middle`(anchor: SquareImage.Anchor) throws {
        let square = try #require(SquareImage.make(banded(width: 40, height: 120, vertical: true), anchor: anchor, maxSide: 512))
        #expect(square.width == 40 && square.height == 40)
        #expect(try band(square, x: 20, y: 20) == (anchor == .top ? 0 : 1))
    }

    @Test(arguments: [SquareImage.Anchor.top, .center])
    func `A landscape picture is cut from its middle, whatever the anchor`(anchor: SquareImage.Anchor) throws {
        let square = try #require(SquareImage.make(banded(width: 120, height: 40, vertical: false), anchor: anchor, maxSide: 512))
        #expect(square.width == square.height)
        #expect(try band(square, x: 20, y: 20) == 1)
    }

    @Test
    func `The square is no larger than asked`() throws {
        let square = try #require(SquareImage.make(banded(width: 300, height: 900, vertical: true), anchor: .top, maxSide: 64))
        #expect(square.width == 64 && square.height == 64)
    }

    @Test
    func `An icon is fitted whole into its square, never cut`() throws {
        let square = try #require(SquareImage.fit(banded(width: 120, height: 40, vertical: false), maxSide: 60))
        #expect(square.width == 60 && square.height == 60)
        #expect(try band(square, x: 5, y: 30) == 0 && band(square, x: 30, y: 30) == 1 && band(square, x: 55, y: 30) == 2)
        #expect(try pixel(square, x: 30, y: 2)[3] == 0)
    }

    private func banded(width: Int, height: Int, vertical: Bool) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
        for (index, band) in Self.bands.enumerated() {
            context.setFillColor(red: band.red, green: band.green, blue: band.blue, alpha: 1)
            let rect = vertical
                ? CGRect(x: 0, y: height - (index + 1) * height / 3, width: width, height: height / 3)
                : CGRect(x: index * width / 3, y: 0, width: width / 3, height: height)
            context.fill(rect)
        }
        return try #require(context.makeImage())
    }

    private func band(_ image: CGImage, x: Int, y: Int) throws -> Int {
        let channels = try pixel(image, x: x, y: y).prefix(3)
        return try #require(channels.firstIndex(of: channels.max()!))
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return bytes
    }
}
