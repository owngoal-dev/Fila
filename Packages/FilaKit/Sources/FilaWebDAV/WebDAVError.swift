import FilaBackendKit
import Foundation

public enum WebDAVError: Error, Sendable, Equatable {
    case connectionFailed(reason: String)
    case untrustedCertificate
    case insecureAddress
    case timedOut
    case authenticationFailed
    case accessDenied(path: String)
    case notFound(path: String)
    case alreadyExists(path: String)
    case wrongKind(path: String)
    case changedOnServer(path: String)
    case insufficientStorage
    case notWebDAV
    case invalidResponse
    case server(status: Int, path: String?)
    case disconnected
    case removed
    case descriptorWrite(code: Int32)
    case descriptorRead(code: Int32)

    static func map(_ error: Error) -> WebDAVError {
        if let known = error as? WebDAVError { return known }
        guard let url = error as? URLError else { return .connectionFailed(reason: String(describing: error)) }
        switch url.code {
        case .timedOut: return .timedOut
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .secureConnectionFailed, .clientCertificateRejected:
            return .untrustedCertificate
        case .appTransportSecurityRequiresSecureConnection: return .insecureAddress
        case .userAuthenticationRequired, .userCancelledAuthentication: return .authenticationFailed
        case .cancelled: return .disconnected
        default: return .connectionFailed(reason: url.localizedDescription)
        }
    }

    static func mayHaveBeenSent(_ error: Error) -> Bool {
        guard let url = error as? URLError else { return !(error is WebDAVError) }
        switch url.code {
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
             .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .secureConnectionFailed, .clientCertificateRejected,
             .appTransportSecurityRequiresSecureConnection, .badURL, .unsupportedURL:
            return false
        default:
            return true
        }
    }
}

extension WebDAVError: ConnectivityFailure {
    public var isConnectivityFailure: Bool {
        switch self {
        case .connectionFailed, .timedOut: true
        default: false
        }
    }
}

extension WebDAVError: LocalizedError {
    public var errorDescription: String? {
        let bundle = WebDAVBackend.bundle
        switch self {
        case .connectionFailed:
            return String(localized: "The server could not be reached. Check the address and try again.", bundle: bundle)
        case .untrustedCertificate:
            return String(localized: "The server’s certificate is not trusted by this device. Use an address with a valid certificate, or use http on a trusted network.", bundle: bundle)
        case .insecureAddress:
            return String(localized: "An http address outside the local network cannot be used. Use the server’s https address instead.", bundle: bundle)
        case .timedOut:
            return String(localized: "The server did not answer in time. Try again.", bundle: bundle)
        case .authenticationFailed:
            return String(localized: "The server refused the account name or password. Check them and try again.", bundle: bundle)
        case .accessDenied:
            return String(localized: "This account is not allowed to do that. Try another account, or choose a different item.", bundle: bundle)
        case .notFound:
            return String(localized: "That item is not on the server. Refresh the folder, or choose another item.", bundle: bundle)
        case .alreadyExists:
            return String(localized: "An item with that name already exists. Choose a different name.", bundle: bundle)
        case .wrongKind:
            return String(localized: "The item on the server is not what Fila expected. Refresh the folder and try again.", bundle: bundle)
        case .changedOnServer:
            return String(localized: "The item changed on the server. Refresh the folder and try again.", bundle: bundle)
        case .insufficientStorage:
            return String(localized: "The server is out of space. Free some space on the server and try again.", bundle: bundle)
        case .notWebDAV:
            return String(localized: "This address does not answer as a WebDAV server. Check the full address, including its path, such as /dav for Alist.", bundle: bundle)
        case .invalidResponse:
            return String(localized: "The server sent a reply Fila cannot read. Try again.", bundle: bundle)
        case .server:
            return String(localized: "The server refused this request. Try again.", bundle: bundle)
        case .disconnected:
            return String(localized: "The connection to the server was closed. Try again.", bundle: bundle)
        case .removed:
            return String(localized: "This server was removed from Fila. Add it again in Settings to open it.", bundle: bundle)
        case .descriptorWrite:
            return String(localized: "The file could not be saved on this device. Try again.", bundle: bundle)
        case .descriptorRead:
            return String(localized: "The file could not be read for upload. Try again.", bundle: bundle)
        }
    }
}
