import Foundation

public struct ArchiveSpaceEstimate {
    public private(set) var byteCount: Int64 = 0
    public private(set) var hasUnknownSize = false

    public init(entries: [ArchiveEntry]) {
        for entry in entries where entry.kind == .regular && entry.hardLinkTarget == nil {
            guard let size = entry.byteCount, size >= 0 else { hasUnknownSize = true; continue }
            let (sum, overflow) = byteCount.addingReportingOverflow(size)
            byteCount = overflow ? .max : sum
        }
    }

    private static let warningNumerator: Int64 = 9
    private static let warningDenominator: Int64 = 10
    public static let warningFraction = Double(warningNumerator) / Double(warningDenominator)

    public func needsWarning(availableByteCount: Int64) -> Bool {
        let available = max(0, availableByteCount)
        let whole = available / Self.warningDenominator * Self.warningNumerator
        let remainder = available % Self.warningDenominator * Self.warningNumerator / Self.warningDenominator
        return byteCount > whole + remainder
    }
}
