import ArchiveKit
import Foundation

func archiveFailure(_ handle: OpaquePointer) -> FormatFailure {
    let code = archive_errno(handle)
    if code == ENOSPC { return .system(errno: code) }
    guard let raw = archive_error_string(handle), let message = String(validatingUTF8: raw) else {
        return .system(errno: code == 0 ? EIO : code)
    }
    if message.hasPrefix("Unsupported") || message.hasPrefix("Unrecogni") { return .unsupported(message) }
    if message.localizedCaseInsensitiveContains("passphrase") { return .wrongPassword }
    return .damaged(message)
}
