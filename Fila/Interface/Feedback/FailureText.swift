import FilaProtocol
import Foundation

enum FailureText {
    static func title(for failure: FilaFailure) -> String {
        switch failure.code {
        case .protectedPath: String(localized: "Protected Item")
        case .notPermitted: String(localized: "Not Permitted")
        case .notFound: String(localized: "Not Found")
        case .wrongPassword: String(localized: "Wrong Password")
        case .invalidRequest: String(localized: "Unable to Complete Request")
        default: String(localized: "Operation Failed")
        }
    }

    static func summary(for failure: FilaFailure) -> String {
        var parts: [String] = []
        switch failure.code {
        case .protectedPath:
            parts.append(String(localized: "The device needs this item to start up, so Fila will not delete, move or replace it. You can still edit what is inside it."))
        case .notPermitted:
            parts.append(String(localized: "Fila does not have permission to do this."))
        case .notFound:
            parts.append(failure.systemError == ENOTDIR
                ? String(localized: "Part of this path is a file, not a folder.")
                : String(localized: "This item no longer exists."))
        case .wrongPassword:
            parts.append(String(localized: "The archive password is missing or incorrect. Enter the password and try again."))
        default: break
        }
        if let reason = failure.systemErrorDescription { parts.append(reason) }
        if parts.isEmpty { parts.append(title(for: failure)) }
        return parts.joined(separator: " · ")
    }
}
