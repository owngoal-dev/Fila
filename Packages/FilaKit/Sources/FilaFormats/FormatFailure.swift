import Foundation

public enum FormatFailure: Error, Sendable, Hashable {
    case notRecognised
    case damaged(String)
    case unsupported(String)
    case tooLarge(byteCount: Int64, limit: Int64)
    case cancelled
    case wrongPassword
    case system(errno: Int32)
}

public typealias ProgressHandler = (_ bytesDone: Int64, _ bytesTotal: Int64) -> Bool

let chunkByteCount = 64 * 1024

func checkCancellation(_ progress: ProgressHandler?, _ done: Int64, _ total: Int64) throws {
    guard let progress, !progress(done, total) else { return }
    throw FormatFailure.cancelled
}
