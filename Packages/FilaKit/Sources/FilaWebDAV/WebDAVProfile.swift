import FilaBackendKit
import Foundation

public struct WebDAVProfile: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var address: String
    public var username: String?

    public init(id: UUID = UUID(), name: String, address: String, username: String? = nil) {
        self.id = id
        self.name = name
        self.address = address
        self.username = username
    }

    public var baseURL: URL? {
        guard validationFailure == nil, var components = URLComponents(string: address) else { return nil }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if !components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath += "/" }
        return components.url
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? (URLComponents(string: address)?.host ?? address) : trimmed
    }

    public var detail: String { "\(address) · \(username ?? "anonymous")" }

    public func namesSameServer(as other: WebDAVProfile) -> Bool {
        guard let mine = baseURL, let theirs = other.baseURL else { return false }
        return mine.scheme == theirs.scheme
            && mine.host == theirs.host
            && Self.effectivePort(mine) == Self.effectivePort(theirs)
            && mine.path == theirs.path
    }

    private static func effectivePort(_ url: URL) -> Int { url.port ?? (url.scheme == "https" ? 443 : 80) }

    public var backendID: BackendID { BackendID("webdav:" + id.uuidString) }
    public var credentialKey: String { "wiki.qaq.fila.webdav." + id.uuidString }
    public var preferencesKey: String { "wiki.qaq.fila.webdav." + id.uuidString + ".preferences" }

    public var validationFailure: ValidationFailure? {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .addressMissing }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return .schemeUnsupported }
        guard let host = components.host, !host.isEmpty else { return .addressInvalid }
        if components.user != nil || components.password != nil || components.query != nil || components.fragment != nil {
            return .addressInvalid
        }
        if let port = components.port, !(1 ... 65535).contains(port) { return .addressInvalid }
        return nil
    }

    public enum ValidationFailure: Equatable, Sendable {
        case addressMissing, schemeUnsupported, addressInvalid
    }
}

public struct WebDAVProfileList: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let storageKey = "wiki.qaq.fila.webdav.profiles"

    public var version: Int
    public var profiles: [WebDAVProfile]

    public init(profiles: [WebDAVProfile] = []) {
        version = Self.currentVersion
        self.profiles = profiles
    }
}
