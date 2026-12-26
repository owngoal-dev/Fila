import FilaBackendKit
import Foundation
import Network
import SMBClient

public enum SMBError: Error, Sendable, Equatable {
    case connectionFailed(reason: String)
    case timedOut(operation: String)
    case authenticationFailed
    case shareNotFound(String)
    case accessDenied(path: String)
    case notFound(path: String)
    case alreadyExists(path: String)
    case directoryNotEmpty(path: String)
    case server(status: String, path: String?)
    case disconnected
    case invalidName(String)
    case descriptorWrite(code: Int32)
    case descriptorRead(code: Int32)

    static func map(_ error: Error, path: String?, operation _: String) -> SMBError {
        if let known = error as? SMBError { return known }
        if error is CancellationError { return .disconnected }
        if let response = error as? ErrorResponse {
            let status = NTStatus(response.header.status)
            switch status {
            case .logonFailure: return .authenticationFailed
            case .userSessionDeleted, .networkNameDeleted, .fileClosed: return .disconnected
            case .badNetworkName: return .shareNotFound(path ?? "")
            case .accessDenied: return .accessDenied(path: path ?? "")
            case .objectNameNotFound, .objectPathNotFound, .noSuchFile: return .notFound(path: path ?? "")
            case .objectNameCollision: return .alreadyExists(path: path ?? "")
            case .directoryNotEmpty: return .directoryNotEmpty(path: path ?? "")
            default: return .server(status: status.description, path: path)
            }
        }
        if let connection = error as? ConnectionError {
            switch connection {
            case .cancelled, .disconnected: return .disconnected
            default: return .connectionFailed(reason: String(describing: connection))
            }
        }
        if let network = error as? NWError { return .connectionFailed(reason: network.localizedDescription) }
        return .connectionFailed(reason: String(describing: error))
    }

    var retiresSession: Bool {
        switch self {
        case .connectionFailed, .timedOut, .disconnected: true
        default: false
        }
    }
}

extension SMBError: ConnectivityFailure {
    public var isConnectivityFailure: Bool {
        switch self {
        case .connectionFailed, .timedOut: true
        default: false
        }
    }
}

extension SMBError: LocalizedError {
    public var errorDescription: String? {
        let bundle = SMBBackend.bundle
        switch self {
        case .connectionFailed:
            return String(localized: "The server could not be reached. Check the address and try again.", bundle: bundle)
        case .timedOut:
            return String(localized: "The server did not answer in time. Try again.", bundle: bundle)
        case .authenticationFailed:
            return String(localized: "The server refused the account name or password. Check them and try again.", bundle: bundle)
        case let .shareNotFound(share):
            return String(localized: "The server has no share named “\(share)”. Choose another share.", bundle: bundle)
        case .accessDenied:
            return String(localized: "This account is not allowed to do that. Try another account, or choose a different item.", bundle: bundle)
        case .notFound:
            return String(localized: "That item is not on the server. Refresh the folder, or choose another item.", bundle: bundle)
        case .alreadyExists:
            return String(localized: "An item with that name already exists. Choose a different name.", bundle: bundle)
        case .directoryNotEmpty:
            return String(localized: "The folder on the server is not empty. Remove its contents first.", bundle: bundle)
        case .server:
            return String(localized: "The server refused this request. Try again.", bundle: bundle)
        case .disconnected:
            return String(localized: "The connection to the server was closed. Try again.", bundle: bundle)
        case let .invalidName(name):
            return String(localized: "The name “\(name)” cannot be used on this server. Choose a different name.", bundle: bundle)
        case .descriptorWrite:
            return String(localized: "The file could not be saved on this device. Try again.", bundle: bundle)
        case .descriptorRead:
            return String(localized: "The file could not be read for upload. Try again.", bundle: bundle)
        }
    }
}
