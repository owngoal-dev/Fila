import Foundation

public protocol CredentialStore: AnyObject, Sendable {
    func secret(for key: String) throws -> String?
    func setSecret(_ secret: String?, for key: String) throws
}

public final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String] = [:]
    public var failure: Error?

    public init() {}

    public func secret(for key: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        return secrets[key]
    }

    public func setSecret(_ secret: String?, for key: String) throws {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        secrets[key] = secret
    }

    public var keys: [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(secrets.keys)
    }
}
