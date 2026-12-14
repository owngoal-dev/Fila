import Foundation

public struct HexWindow: Sendable {
    public static func parseOffset(_ text: String) -> Int64? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let offset = text.hasPrefix("0x") ? Int64(text.dropFirst(2), radix: 16) : Int64(text)
        return offset.flatMap { $0 >= 0 ? $0 : nil }
    }

    public static let bytesPerRow = 16
    private let reader: DescriptorReader
    public var byteCount: Int64 { reader.byteCount }

    public init(descriptor: Int32) throws { reader = try DescriptorReader(descriptor: descriptor) }

    public func rowCount(bytesPerRow: Int = HexWindow.bytesPerRow) -> Int64 {
        guard bytesPerRow > 0 else { return 0 }
        let width = Int64(bytesPerRow)
        return byteCount / width + (byteCount % width == 0 ? 0 : 1)
    }

    public func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, offset < byteCount, count > 0 else { return Data() }
        return try reader.readUpTo(at: offset, count: Int(min(Int64(count), byteCount - offset)))
    }

    public func rows(_ range: Range<Int64>, bytesPerRow: Int = HexWindow.bytesPerRow) throws -> Data {
        let rows = range.clamped(to: 0 ..< rowCount(bytesPerRow: bytesPerRow))
        guard bytesPerRow > 0, range.lowerBound >= 0, !rows.isEmpty else { return Data() }
        let width = Int64(bytesPerRow)
        let (length, overflow) = Int64(rows.count).multipliedReportingOverflow(by: width)
        return try read(at: rows.lowerBound * width, count: Int(overflow ? byteCount : min(length, byteCount)))
    }
}
