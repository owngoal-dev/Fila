import CoreGraphics

public enum SquareImage {
    public enum Anchor: Sendable { case center, top }

    public static func make(_ image: CGImage, anchor: Anchor, maxSide: Int) -> CGImage? {
        let source = min(image.width, image.height)
        let side = min(source, maxSide)
        guard source > 0, side > 0 else { return nil }
        let crop = CGRect(x: (image.width - source) / 2, y: anchor == .top ? 0 : (image.height - source) / 2, width: source, height: source)
        guard let square = image.cropping(to: crop) else { return nil }
        return draw(square, side: side, in: CGRect(x: 0, y: 0, width: side, height: side))
    }

    public static func fit(_ image: CGImage, maxSide: Int) -> CGImage? {
        let long = max(image.width, image.height)
        let side = min(long, maxSide)
        guard long > 0, side > 0 else { return nil }
        let scale = CGFloat(side) / CGFloat(long)
        let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
        return draw(image, side: side, in: CGRect(x: (CGFloat(side) - width) / 2, y: (CGFloat(side) - height) / 2, width: width, height: height))
    }

    private static func draw(_ image: CGImage, side: Int, in box: CGRect) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: box)
        return context.makeImage()
    }
}
