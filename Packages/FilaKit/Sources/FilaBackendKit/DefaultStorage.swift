import Foundation

@MainActor
public protocol DefaultStorage<Value> {
    associatedtype Value: Codable
    func load() throws -> Value?
    func save(_ value: Value) throws
}

@MainActor
public final class UserDefaultsStorage<Value: Codable>: DefaultStorage {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String) {
        self.defaults = defaults
        self.key = key
    }

    public func load() throws -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try JSONDecoder().decode(Value.self, from: data)
    }

    public func save(_ value: Value) throws {
        try defaults.set(JSONEncoder().encode(value), forKey: key)
    }
}

@MainActor
public final class MemoryStorage<Value: Codable>: DefaultStorage {
    public private(set) var stored: Value?
    public private(set) var saveCount = 0
    public var failure: Error?

    public init(_ initial: Value? = nil) { stored = initial }

    public func load() throws -> Value? {
        if let failure { throw failure }
        return stored
    }

    public func save(_ value: Value) throws {
        if let failure { throw failure }
        stored = value
        saveCount += 1
    }
}
