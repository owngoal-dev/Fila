import FilaBackendKit
import FilaLog
import Foundation

extension Notification.Name {
    static let filaPreferencesChanged = Notification.Name("wiki.qaq.fila.preferences")
}

enum LaunchLocation: RawRepresentable, Equatable {
    case root, home, lastVisited, folder(String)

    init?(rawValue: String) {
        switch rawValue {
        case "root": self = .root
        case "home": self = .home
        case "lastVisited": self = .lastVisited
        default:
            guard rawValue.hasPrefix("/") else { return nil }
            self = .folder(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .root: "root"
        case .home: "home"
        case .lastVisited: "lastVisited"
        case let .folder(path): path
        }
    }
}

@MainActor
final class AppPreferences {
    static let shared = AppPreferences()
    private let defaults = UserDefaults.standard
    private init() {}

    var launchLocation: LaunchLocation {
        get { defaults.string(forKey: "launchLocation").flatMap(LaunchLocation.init) ?? .lastVisited }
        set { defaults.set(newValue.rawValue, forKey: "launchLocation") }
    }

    var launchDirectory: String {
        let session = FileSession.shared
        if case .local(.container) = session.hello?.backend { return session.local.rootPath }
        switch launchLocation {
        case .root: return session.local.rootPath
        case .home: return FileManager.default.fileExists(atPath: "/var/mobile") ? "/var/mobile" : session.local.rootPath
        case .lastVisited: return session.lastDirectoryPath
        case let .folder(path): return path
        }
    }

    var usesTrash: Bool {
        get { bool("usesTrash", default: true) }
        set { defaults.set(newValue, forKey: "usesTrash") }
    }

    var usesCompactLayout: Bool {
        get { bool("usesCompactLayout", default: false) }
        set { defaults.set(newValue, forKey: "usesCompactLayout") }
    }

    var wrapsLines: Bool {
        get { bool("wrapsLines", default: true) }
        set { defaults.set(newValue, forKey: "wrapsLines") }
    }

    var highlightsSyntax: Bool {
        get { bool("highlightsSyntax", default: true) }
        set { defaults.set(newValue, forKey: "highlightsSyntax") }
    }

    var redirectsScriptInterpreters: Bool {
        get { bool("redirectsScriptInterpreters", default: true) }
        set { defaults.set(newValue, forKey: "redirectsScriptInterpreters") }
    }

    var serverPort: UInt16 {
        get {
            let stored = defaults.integer(forKey: "serverPort")
            return (1024 ... 65535).contains(stored) ? UInt16(stored) : 8080
        }
        set { defaults.set(Int(newValue), forKey: "serverPort") }
    }

    var serverUsername: String {
        get { nonEmpty("serverUsername") ?? "fila" }
        set { defaults.set(newValue, forKey: "serverUsername") }
    }

    var serverPassword: String {
        get {
            if let stored = nonEmpty("serverPassword") { return stored }
            let alphabet = Array("abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
            let generated = String((0 ..< 10).map { _ in alphabet.randomElement()! })
            defaults.set(generated, forKey: "serverPassword")
            return generated
        }
        set { defaults.set(newValue, forKey: "serverPassword") }
    }

    var serverRoot: String {
        get { nonEmpty("serverRoot") ?? Self.defaultServerRoot }
        set { defaults.set(newValue, forKey: "serverRoot") }
    }

    private static var defaultServerRoot: String {
        (try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true).path)
            ?? NSHomeDirectory() + "/Documents"
    }

    var keepsServerRunningInBackground: Bool {
        get { bool("serverBackground", default: false) }
        set { defaults.set(newValue, forKey: "serverBackground") }
    }

    var recordsRecents: Bool {
        get { bool("recordsRecents", default: true) }
        set {
            defaults.set(newValue, forKey: "recordsRecents")
            for backend in BackendComposition.fileBackends {
                do { try backend.setRecordsVisits(newValue) }
                catch { FilaLog.error("history policy not applied to \(backend.id): \(error)") }
            }
        }
    }

    private func bool(_ key: String, default fallback: Bool) -> Bool {
        defaults.object(forKey: key) as? Bool ?? fallback
    }

    private func nonEmpty(_ key: String) -> String? {
        guard let value = defaults.string(forKey: key), !value.isEmpty else { return nil }
        return value
    }
}
