import FilaBackendKit
import Foundation

public struct SMBProfile: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var share: String
    public var domain: String?
    public var username: String?

    public static let defaultPort = 445

    public init(
        id: UUID = UUID(), name: String, host: String, port: Int = SMBProfile.defaultPort,
        share: String, domain: String? = nil, username: String? = nil,
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.share = share
        self.domain = domain
        self.username = username
    }

    public var isGuest: Bool { username == nil }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "\(share) — \(host)" : trimmed
    }

    public var address: String {
        let origin = port == SMBProfile.defaultPort ? host : "\(host):\(port)"
        let account = username.map { user in domain.map { "\($0)\\\(user)" } ?? user } ?? "guest"
        return "smb://\(origin)/\(share) · \(account)"
    }

    public func namesSameShare(as other: SMBProfile) -> Bool {
        host.caseInsensitiveCompare(other.host) == .orderedSame
            && port == other.port
            && share.caseInsensitiveCompare(other.share) == .orderedSame
    }

    public var backendID: BackendID { BackendID("smb:" + id.uuidString) }
    public var credentialKey: String { "wiki.qaq.fila.smb." + id.uuidString }
    public var preferencesKey: String { "wiki.qaq.fila.smb." + id.uuidString + ".preferences" }

    public var validationFailure: ValidationFailure? {
        if host.trimmingCharacters(in: .whitespaces).isEmpty { return .hostMissing }
        if host.contains(where: { $0 == "/" || $0 == "\\" || $0 == " " }) { return .hostInvalid }
        guard (1 ... 65535).contains(port) else { return .portInvalid }
        if share.trimmingCharacters(in: .whitespaces).isEmpty { return .shareMissing }
        if share.contains(where: { $0 == "/" || $0 == "\\" }) { return .shareInvalid }
        if let username, username.trimmingCharacters(in: .whitespaces).isEmpty { return .usernameMissing }
        return nil
    }

    public enum ValidationFailure: Equatable, Sendable {
        case hostMissing, hostInvalid, portInvalid, shareMissing, shareInvalid, usernameMissing
    }
}

public struct SMBProfileList: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let storageKey = "wiki.qaq.fila.smb.profiles"

    public var version: Int
    public var profiles: [SMBProfile]

    public init(profiles: [SMBProfile] = []) {
        version = Self.currentVersion
        self.profiles = profiles
    }
}
