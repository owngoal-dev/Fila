import Foundation

public struct InstalledApp: Hashable, Sendable {
    public var name: String
    public var bundleIdentifier: String
    public var bundlePath: String
    public var dataPath: String?
    public var groupPaths: [String: String] = [:]
    public var details: [Detail] = []

    public struct Detail: Hashable, Sendable {
        public var label: String
        public var value: String
        public init(label: String, value: String) { self.label = label; self.value = value }
    }

    public struct Location: Hashable, Sendable {
        public enum Kind: Hashable, Sendable { case bundle, data, group(String) }
        public let kind: Kind
        public let path: String
    }

    public init(
        name: String, bundleIdentifier: String, bundlePath: String, dataPath: String?,
        groupPaths: [String: String] = [:], details: [Detail] = [],
    ) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.bundlePath = bundlePath
        self.dataPath = dataPath
        self.groupPaths = groupPaths
        self.details = details
    }

    public static func name(_ candidates: String?..., identifier: String) -> String {
        let blank = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        for candidate in candidates {
            let name = candidate?.trimmingCharacters(in: blank) ?? ""
            if !name.isEmpty { return name }
        }
        return String(identifier.split(separator: ".").last ?? Substring(identifier))
    }

    public var isUserApp: Bool { bundlePath.contains("/Bundle/Application/") }

    public var locations: [Location] {
        var locations = [Location(kind: .bundle, path: bundlePath)]
        if let path = dataPath { locations.append(Location(kind: .data, path: path)) }
        locations += groupPaths.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { Location(kind: .group($0.key), path: $0.value) }
        return locations
    }
}

public enum AppSort: String, CaseIterable, Sendable { case name, identifier }

public enum AppScope: String, CaseIterable, Sendable {
    case all, user, system

    public func includes(_ app: InstalledApp) -> Bool {
        switch self {
        case .all: true
        case .user: app.isUserApp
        case .system: !app.isUserApp
        }
    }
}
