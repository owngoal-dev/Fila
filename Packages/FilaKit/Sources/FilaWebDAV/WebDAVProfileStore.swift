import FilaBackendKit
import Foundation

@MainActor
public final class WebDAVProfileStore {
    public private(set) var profiles: [WebDAVProfile]
    public private(set) var loadFailure: Error?

    private let storage: any DefaultStorage<WebDAVProfileList>
    private let credentials: any CredentialStore

    public init(storage: any DefaultStorage<WebDAVProfileList>, credentials: any CredentialStore) {
        self.storage = storage
        self.credentials = credentials
        do {
            profiles = try storage.load()?.profiles ?? []
        } catch {
            profiles = []
            loadFailure = error
        }
    }

    public func profile(_ id: UUID) -> WebDAVProfile? { profiles.first { $0.id == id } }

    public func save(_ profile: WebDAVProfile, password: String?? = nil) throws {
        if let loadFailure { throw loadFailure }
        let previous = profiles
        var next = profiles
        if let index = next.firstIndex(where: { $0.id == profile.id }) { next[index] = profile }
        else { next.append(profile) }
        try storage.save(WebDAVProfileList(profiles: next))
        profiles = next
        if let password {
            do {
                try credentials.setSecret(password, for: profile.credentialKey)
            } catch {
                if (try? storage.save(WebDAVProfileList(profiles: previous))) != nil { profiles = previous }
                throw error
            }
        }
    }

    public func remove(_ id: UUID) throws {
        if let loadFailure { throw loadFailure }
        guard let profile = profile(id) else { return }
        let next = profiles.filter { $0.id != id }
        try storage.save(WebDAVProfileList(profiles: next))
        profiles = next
        try credentials.setSecret(nil, for: profile.credentialKey)
    }

    public func password(for profile: WebDAVProfile) throws -> String? {
        try credentials.secret(for: profile.credentialKey)
    }
}
