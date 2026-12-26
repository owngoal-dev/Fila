import FilaBackendKit
import FilaFormats
import FilaProtocol
import FilaRemote
import Foundation

enum FailureMessage {
    static func text(for error: Error, whileWriting: Bool = false) -> String {
        switch error {
        case let failure as FilaFailure: message(for: failure, whileWriting: whileWriting)
        case let failure as FormatFailure: message(for: failure)
        case let refusal as TransferRefusal: message(for: refusal)
        case let shortfall as TransferShortfall: message(for: shortfall)
        case let write as WriteFailure: message(for: write)
        case let download as URLDownload.Failure: message(for: download)
        case let connection as any ConnectivityFailure where connection.isConnectivityFailure && NetworkReachability.shared.isDenied: networkDenied
        default: error.localizedDescription
        }
    }

    private static var networkDenied: String {
        String(localized: "Fila is not allowed to use the network. Allow wireless data for Fila in Settings, then try again.")
    }

    private static func message(for download: URLDownload.Failure) -> String {
        switch download {
        case .unsupportedScheme: String(localized: "Only http and https links can be downloaded.")
        case let .httpStatus(status): String(localized: "The server answered with an error (HTTP \(status)). Check the link and try again.")
        case .noBody: String(localized: "The server sent nothing to download. Check the link and try again.")
        case .networkDenied: networkDenied
        }
    }

    private static func message(for refusal: TransferRefusal) -> String {
        switch refusal {
        case .nothingToTransfer:
            String(localized: "There is nothing to transfer.")
        case let .conflictingNames(name):
            String(localized: "Two selected items are both named “\(name)” and would use the same destination. Rename one or transfer them separately.")
        case .sameLocation:
            String(localized: "This item is already in the destination folder. Choose another folder.")
        case .insideSource:
            String(localized: "A folder cannot be copied or moved into itself or one of its subfolders. Choose a destination outside this folder.")
        case .sourceNotWritable:
            String(localized: "Items on this server can be copied but not moved. They cannot be deleted from this location.")
        case .destinationNotWritable:
            String(localized: "This location does not accept files. Choose another folder.")
        case let .insufficientStagingSpace(needed, available):
            String(localized: "Transferring between servers needs \(FilePresentation.byteLabel(needed)) of free space on this device for a temporary copy, and only \(FilePresentation.byteLabel(available)) is free. Free up space and try again.")
        case let .sizeMismatch(path, expected, found):
            String(localized: "“\(path.name ?? path.description)” is \(FilePresentation.byteLabel(found)) at the destination instead of \(FilePresentation.byteLabel(expected)). The original was kept. Look in the destination folder before trying again.")
        }
    }

    private static func message(for shortfall: TransferShortfall) -> String {
        var lines: [String] = []
        if !shortfall.uncertain.isEmpty {
            lines.append(String(localized: "The server did not confirm saving \(names(shortfall.uncertain)). Look in the destination folder before trying again; the originals were kept."))
        }
        if !shortfall.retained.isEmpty {
            lines.append(String(localized: "Copied, but \(shortfall.retained.count) items could not be removed from the source and were kept there: \(names(shortfall.retained))."))
        }
        if !shortfall.skipped.isEmpty {
            lines.append(String(localized: "\(shortfall.skipped.count) links or special files cannot be copied between locations and were skipped: \(names(shortfall.skipped))."))
        }
        return lines.joined(separator: "\n\n")
    }

    private static func message(for write: WriteFailure) -> String {
        switch write {
        case let .alreadyExists(path):
            String(localized: "“\(path.name ?? path.description)” already exists at the destination. Rename it or choose another folder.")
        case let .notFound(path):
            String(localized: "“\(path.name ?? path.description)” no longer exists.")
        case let .notEmpty(path):
            String(localized: "The folder “\(path.name ?? path.description)” is not empty and cannot be replaced. Rename it or choose another folder.")
        case let .publicationUnknown(path):
            String(localized: "The server did not confirm saving “\(path.name ?? path.description)”. Look in the destination folder before trying again.")
        }
    }

    private static func names(_ paths: [ServicePath]) -> String {
        let shown = paths.prefix(3).map { "“\($0.name ?? $0.description)”" }.joined(separator: ", ")
        return paths.count > 3 ? shown + " " + String(localized: "and \(paths.count - 3) more") : shown
    }

    private static func message(for failure: FilaFailure, whileWriting: Bool) -> String {
        if let reason = failure.reason {
            return switch reason {
            case .sameLocation: String(localized: "This item is already in the destination folder. Choose another folder.")
            case .sameItem: String(localized: "The source and destination refer to the same item, even though their paths differ. Choose another destination.")
            case .insideSource: String(localized: "A folder cannot be copied or moved into itself or one of its subfolders. Choose a destination outside this folder.")
            case .overlappingSources: String(localized: "The selection includes the same item more than once, or both a folder and an item inside it. Change the selection and try again.")
            case .conflictingNames: String(localized: "Two selected items have the same name and would use the same destination. Rename one or transfer them separately.")
            case .differentItemKinds: String(localized: "A file and a folder have the same name at the destination. Rename one or choose another folder.")
            }
        }
        switch failure.systemError {
        case ENOSPC: return String(localized: "There is not enough free space to finish this operation safely. Free up space or choose another destination.")
        case EROFS: return String(localized: "The destination is read-only. Choose a writable folder.")
        case ENOTEMPTY: return String(localized: "The destination folder is not empty and cannot be replaced. Rename the item or choose another folder.")
        case ENOTDIR: return String(localized: "Part of the path is a file instead of a folder. Choose an existing destination folder.")
        case ELOOP: return String(localized: "A symbolic link in this path cannot be followed. Choose the item's real location.")
        default: break
        }
        var lines: [String] = []
        switch failure.code {
        case .protectedPath:
            lines.append(whileWriting
                ? String(localized: "The device needs this item to start up, so Fila will not replace it. You can still edit what is inside it.")
                : String(localized: "The device needs this item to start up, so Fila will not delete, move or replace it. You can still edit what is inside it."))
        case .notPermitted: lines.append(String(localized: "Fila does not have permission to do this."))
        case .notFound: lines.append(String(localized: "This item no longer exists."))
        case .cancelled: lines.append(String(localized: "Cancelled."))
        case .invalidRequest: lines.append(String(localized: "Fila could not complete this request. Try again."))
        case .wrongPassword: lines.append(String(localized: "The archive password is missing or incorrect. Enter the password and try again."))
        case .success, .operationFailed: break
        }
        if let reason = failure.systemErrorDescription { lines.append(reason) }
        if lines.isEmpty { lines.append(String(localized: "The operation failed. Try again.")) }
        return lines.joined(separator: "\n")
    }

    private static func message(for failure: FormatFailure) -> String {
        switch failure {
        case .notRecognised: String(localized: "This file could not be opened. Open it as Hex to see its contents.")
        case let .damaged(detail): String(format: String(localized: "This file is damaged: %@."), detail)
        case let .unsupported(detail): String(format: String(localized: "Fila does not support this: %@."), detail)
        case let .tooLarge(byteCount, limit):
            String(format: String(localized: "This file is too large (%@). The viewer supports files up to %@."), FilePresentation.byteLabel(byteCount), FilePresentation.byteLabel(limit))
        case .cancelled: String(localized: "Cancelled.")
        case .wrongPassword: String(localized: "The archive password is missing or incorrect. Enter the password and try again.")
        case let .system(code): String(format: String(localized: "The operation failed: %@."), String(cString: strerror(code)))
        }
    }
}
