import Foundation

/// Read-only `fila://` URL destinations; unauthenticated entry point so no mutating verbs exist.
enum FilaLink: Equatable {
    case activate
    case locate(String)
    case directory(String)
    case newTab(String)
    case reveal(String)
    case view(String)
    case info(String)
    case search(query: String, root: String)
    case app(bundle: String, container: AppContainer)
    case installedApps
    case settings

    enum AppContainer: String { case bundle, data }
}

extension FilaLink {
    static let scheme = "fila"
    static let pathByteLimit = 1024
    static let queryByteLimit = 256
    static let bundleByteLimit = 256

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == Self.scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }

        // First value wins on duplicated query keys.
        var values: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard let value = item.value else { continue }
            let name = item.name.lowercased()
            if values[name] == nil { values[name] = value }
        }
        let wantsNewTab = values["tab"]?.lowercased() == "new"
        let verb = components.host?.lowercased() ?? ""

        guard !verb.isEmpty else {
            if components.path.isEmpty, components.query == nil, components.fragment == nil {
                self = .activate
                return
            }
            guard let path = Self.canonical(components.path) else { return nil }
            self = wantsNewTab ? .newTab(path) : .locate(path)
            return
        }

        switch verb {
        case "open":
            guard let path = Self.path(values) else { return nil }
            self = wantsNewTab ? .newTab(path) : .locate(path)
        case "reveal":
            guard let path = Self.path(values) else { return nil }
            self = .reveal(path)
        case "view":
            if components.queryItems?.contains(where: { $0.name.lowercased() == "path" }) == true {
                guard let path = Self.path(values) else { return nil }
                self = .view(path)
            } else {
                guard let path = Self.canonical(components.path) else { return nil }
                self = .locate(path)
            }
        case "info":
            guard let path = Self.path(values) else { return nil }
            self = .info(path)
        case "search":
            guard let query = values["query"], Self.isPlausibleQuery(query) else { return nil }
            self = .search(query: query, root: Self.path(values) ?? "/")
        case "app":
            guard let bundle = values["bundle"], Self.isBundleIdentifier(bundle) else { return nil }
            let container = values["container"].flatMap { AppContainer(rawValue: $0.lowercased()) } ?? .bundle
            self = .app(bundle: bundle, container: container)
        case "apps": self = .installedApps
        case "settings": self = .settings
        default: return nil
        }
    }

    private static func path(_ values: [String: String]) -> String? {
        values["path"].flatMap(canonical)
    }

    static func canonical(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= pathByteLimit, !path.contains("\0") else { return nil }
        var stack: [Substring] = []
        for component in path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..": _ = stack.popLast()
            default: stack.append(component)
            }
        }
        return "/" + stack.joined(separator: "/")
    }

    static func isPlausibleQuery(_ query: String) -> Bool {
        !query.isEmpty && query.utf8.count <= queryByteLimit && !query.contains("\0")
    }

    static func isBundleIdentifier(_ identifier: String) -> Bool {
        guard !identifier.isEmpty, identifier.utf8.count <= bundleByteLimit else { return false }
        return identifier.unicodeScalars.allSatisfy {
            ("a" ... "z").contains($0) || ("A" ... "Z").contains($0) || ("0" ... "9").contains($0)
                || $0 == "." || $0 == "-" || $0 == "_"
        }
    }
}
