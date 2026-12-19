import Foundation
import UIKit

extension Notification.Name {
    static let filaTabsChanged = Notification.Name("wiki.qaq.fila.tabs")
}

struct BrowserTab: Codable {
    var id = UUID()
    var stack: [String]
    var offsets: [String: Double] = [:]
    var selection: String?

    var path: String { stack.last ?? "/" }

    var title: String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? "/" : name
    }

    @MainActor static func chain(to path: String) -> [String] {
        var chain = ["/"]
        var prefix = ""
        for component in path.split(separator: "/") {
            prefix += "/" + component
            chain.append(prefix)
        }
        if case .local(.container) = FileSession.shared.hello?.backend {
            let root = FileSession.shared.local.rootPath
            let roots = [root, URL(fileURLWithPath: root).resolvingSymlinksInPath().path]
            if let start = chain.firstIndex(where: roots.contains) { return Array(chain[start...]) }
        }
        return chain
    }
}

extension BrowserTab {
    @MainActor init(path: String) { self.init(stack: Self.chain(to: path)) }
}

@MainActor
final class BrowserTabStore {
    private static let limit = 16
    private static let depthLimit = 32
    private static let orphanLimit = 8
    private static let restorationWindow: TimeInterval = 10

    private static var live: Set<String> = []
    private static var handshakeNoted = false
    static var launchedAt = Date()

    static func noteHandshake() {
        guard !handshakeNoted else { return }
        handshakeNoted = true
        launchedAt = Date()
    }

    private struct State {
        var tabs: [BrowserTab]
        var currentID: UUID
    }

    private let defaults: UserDefaults
    let sessionIdentifier: String
    private var state: State?

    init(sessionIdentifier: String, defaults: UserDefaults = .standard) {
        self.sessionIdentifier = sessionIdentifier
        self.defaults = defaults
        Self.live.insert(sessionIdentifier)
    }

    deinit {
        let session = sessionIdentifier
        if Thread.isMainThread {
            MainActor.assumeIsolated { _ = Self.live.remove(session) }
        } else {
            Task { @MainActor in _ = Self.live.remove(session) }
        }
    }

    private var loaded: State {
        get {
            if let state { return state }
            let state = load()
            self.state = state
            return state
        }
        set { state = newValue }
    }

    var tabs: [BrowserTab] { loaded.tabs }
    var currentID: UUID { loaded.currentID }
    var isFull: Bool { tabs.count >= Self.limit }

    var current: BrowserTab {
        let state = loaded
        return state.tabs.first { $0.id == state.currentID } ?? state.tabs[0]
    }

    @discardableResult
    func open(_ path: String, selection: String? = nil) -> BrowserTab? {
        guard !isFull else { return nil }
        var tab = BrowserTab(path: path)
        tab.selection = selection
        loaded.tabs.append(tab)
        loaded.currentID = tab.id
        save()
        return tab
    }

    func openFromLink(_ path: String, selection: String? = nil) -> Bool {
        if let index = tabs.firstIndex(where: { $0.path == path }) {
            if let selection { loaded.tabs[index].selection = selection }
            select(loaded.tabs[index].id)
            return true
        }
        return open(path, selection: selection) != nil
    }

    func select(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        loaded.currentID = id
        save()
    }

    func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        loaded.tabs.remove(at: index)
        if loaded.tabs.isEmpty {
            loaded.tabs = [BrowserTab(path: AppPreferences.shared.launchDirectory)]
        }
        if loaded.currentID == id {
            loaded.currentID = loaded.tabs[min(index, loaded.tabs.count - 1)].id
        }
        save()
    }

    func closeAll() {
        loaded.tabs = [BrowserTab(path: AppPreferences.shared.launchDirectory)]
        loaded.currentID = loaded.tabs[0].id
        save()
    }

    func reorder(to order: [UUID]) {
        guard Set(order) == Set(tabs.map(\.id)) else { return }
        let tabs = tabs
        loaded.tabs = order.compactMap { id in tabs.first { $0.id == id } }
        // Silent: called inside the diffable data source's reorder commit where a reentrant apply aborts UIKit.
        save(notify: false)
    }

    func record(_ id: UUID, stack: [String], offsets: [String: Double], selection: String?) {
        guard let top = stack.last, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let isChain = zip(stack, stack.dropFirst()).allSatisfy { ($1 as NSString).deletingLastPathComponent == $0 }
        let trimmed = Array((isChain ? stack : BrowserTab.chain(to: top)).suffix(Self.depthLimit))
        loaded.tabs[index].stack = trimmed
        loaded.tabs[index].offsets = offsets.filter { trimmed.contains($0.key) }
        loaded.tabs[index].selection = selection
        save(notify: false)
    }

    // MARK: - Storage

    private enum Key {
        static let tabs = "tabState"
        static let current = "currentTab"
        static let written = "tabsWritten"
        static let legacyList = "tabs"

        static func of(_ base: String, _ session: String) -> String { "\(base).\(session)" }
    }

    private struct Adoption {
        var session: String?
        var tabs: [BrowserTab]
        var current: UUID?
    }

    private func load() -> State {
        if AppPreferences.shared.launchLocation != .lastVisited {
            let tab = BrowserTab(path: AppPreferences.shared.launchDirectory)
            let state = State(tabs: [tab], currentID: tab.id)
            self.state = state
            save(notify: false)
            return state
        }
        var stored = Self.read(Key.of(Key.tabs, sessionIdentifier), current: Key.of(Key.current, sessionIdentifier), from: defaults)
        var adoption: Adoption?
        if stored == nil, Date().timeIntervalSince(Self.launchedAt) < Self.restorationWindow {
            adoption = adoptOrphan()
            stored = adoption.map { ($0.tabs, $0.current) }
        }
        var tabs = stored?.tabs ?? []
        var current = stored?.current
        if adoption != nil {
            var renamed: [UUID: UUID] = [:]
            for index in tabs.indices {
                let id = UUID()
                renamed[tabs[index].id] = id
                tabs[index].id = id
            }
            current = current.flatMap { renamed[$0] }
        }
        if case .local(.container) = FileSession.shared.hello?.backend {
            let root = FileSession.shared.local.rootPath
            let roots = [root, URL(fileURLWithPath: root).resolvingSymlinksInPath().path]
            for index in tabs.indices {
                let path = tabs[index].path
                if roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                    tabs[index].stack = BrowserTab.chain(to: path)
                } else {
                    tabs[index].stack = BrowserTab.chain(to: root)
                    tabs[index].offsets = [:]
                    tabs[index].selection = nil
                }
            }
        }
        if tabs.isEmpty {
            tabs = [BrowserTab(path: AppPreferences.shared.launchDirectory)]
        }
        let state = State(tabs: tabs, currentID: tabs.first { $0.id == current }?.id ?? tabs[0].id)
        if let adoption {
            // Persist under this session before removing the orphan's keys so a kill cannot lose the list.
            self.state = state
            save(notify: false)
            Self.remove(adoption.session, from: defaults)
        }
        return state
    }

    private static func read(_ tabsKey: String, current currentKey: String, from defaults: UserDefaults) -> (tabs: [BrowserTab], current: UUID?)? {
        guard let data = defaults.data(forKey: tabsKey),
              let decoded = try? JSONDecoder().decode([BrowserTab].self, from: data) else { return nil }
        return (decoded.filter { !$0.stack.isEmpty }, defaults.string(forKey: currentKey).flatMap(UUID.init(uuidString:)))
    }

    private func adoptOrphan() -> Adoption? {
        let orphans = Self.orphans(in: defaults)
        for orphan in orphans.dropFirst(Self.orphanLimit) { Self.remove(orphan, from: defaults) }
        for session in orphans.prefix(Self.orphanLimit) {
            if let list = Self.readOrphan(session, from: defaults) {
                return Adoption(session: session, tabs: list.tabs, current: list.current)
            }
            Self.remove(session, from: defaults)
        }
        return nil
    }

    private static func readOrphan(_ session: String?, from defaults: UserDefaults) -> (tabs: [BrowserTab], current: UUID?)? {
        if let session { return read(Key.of(Key.tabs, session), current: Key.of(Key.current, session), from: defaults) }
        if let shared = read(Key.tabs, current: Key.current, from: defaults) { return shared }
        let paths = defaults.stringArray(forKey: Key.legacyList) ?? []
        return paths.isEmpty ? nil : (paths.map { BrowserTab(path: $0) }, nil)
    }

    private static func orphans(in defaults: UserDefaults) -> [String?] {
        let held = Set(UIApplication.shared.openSessions.map(\.persistentIdentifier)).union(live)
        let prefix = Key.tabs + "."
        var found: [(session: String?, written: Double)] = []
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let session = String(key.dropFirst(prefix.count))
            guard !session.isEmpty, !held.contains(session) else { continue }
            found.append((session, defaults.double(forKey: Key.of(Key.written, session))))
        }
        if defaults.object(forKey: Key.tabs) != nil || defaults.object(forKey: Key.legacyList) != nil {
            found.append((nil, -.infinity))
        }
        return found.sorted { $0.written > $1.written }.map(\.session)
    }

    private static func remove(_ session: String?, from defaults: UserDefaults) {
        if let session {
            for base in [Key.tabs, Key.current, Key.written] {
                defaults.removeObject(forKey: Key.of(base, session))
            }
        } else {
            defaults.removeObject(forKey: Key.tabs)
            defaults.removeObject(forKey: Key.current)
            defaults.removeObject(forKey: Key.legacyList)
        }
    }

    static func forget(_ sessions: some Sequence<String>, defaults: UserDefaults = .standard) {
        for session in sessions {
            remove(session, from: defaults)
            live.remove(session)
        }
    }

    private func save(notify: Bool = true) {
        let state = loaded
        defaults.set(try? JSONEncoder().encode(state.tabs), forKey: Key.of(Key.tabs, sessionIdentifier))
        defaults.set(state.currentID.uuidString, forKey: Key.of(Key.current, sessionIdentifier))
        defaults.set(Date().timeIntervalSinceReferenceDate, forKey: Key.of(Key.written, sessionIdentifier))
        if notify { NotificationCenter.default.post(name: .filaTabsChanged, object: self) }
    }
}
