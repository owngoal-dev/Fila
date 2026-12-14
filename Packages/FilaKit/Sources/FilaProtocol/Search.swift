import Foundation

public struct SearchQuery: Sendable, Hashable, Codable {
    public var text: String
    public var isCaseSensitive: Bool
    public var includesHidden: Bool
    public var isGlob: Bool

    public init(text: String, isCaseSensitive: Bool = false, includesHidden: Bool = false, isGlob: Bool = false) {
        self.text = text
        self.isCaseSensitive = isCaseSensitive
        self.includesHidden = includesHidden
        self.isGlob = isGlob
    }
}

public struct SearchMatch: Sendable, Hashable {
    public var directory: String
    public var node: FileNode

    public init(directory: String, node: FileNode) {
        self.directory = directory
        self.node = node
    }

    public var path: String {
        directory == "/" ? "/" + node.name : directory + "/" + node.name
    }
}

public struct SearchLimits: OptionSet, Sendable, Hashable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let resultCount = SearchLimits(rawValue: 1 << 0)
    public static let depth = SearchLimits(rawValue: 1 << 1)
    public static let unreadable = SearchLimits(rawValue: 1 << 2)
}

public struct SearchBatch: Sendable, Hashable {
    public var matches: [SearchMatch]
    public var limits: SearchLimits

    public init(matches: [SearchMatch], limits: SearchLimits = []) {
        self.matches = matches
        self.limits = limits
    }
}
