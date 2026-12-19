import FilaBackendKit
import FilaLog
import Foundation

@MainActor
final class FileClipboard {
    static let shared = FileClipboard()

    private(set) var items: [FileLocation] = []
    private(set) var isCut = false

    struct Paste {
        let id = UUID()
        fileprivate let revision: UUID
        let items: [FileLocation]
    }

    private var revision = UUID()
    private var activePaste: Paste?

    var isEmpty: Bool { items.isEmpty }
    var isPasting: Bool { activePaste?.revision == revision }

    private init() {}

    func take(_ paths: [String], cut: Bool) {
        let local = FileSession.shared.local
        let located = paths.compactMap { path -> FileLocation? in
            guard let servicePath = local.servicePath(forAbsolute: path) else {
                FilaLog.warning("clipboard: \(path) is outside the local root and was not taken")
                return nil
            }
            return FileLocation(backend: local.id, path: servicePath)
        }
        take(located, cut: cut)
    }

    func take(_ items: [FileLocation], cut: Bool) {
        guard !items.isEmpty else { return }
        FilaLog.info("clipboard \(cut ? "cut" : "copied") \(items.count) item(s) on \(Set(items.map(\.backend.rawValue)).sorted().joined(separator: ", "))")
        revision = UUID()
        self.items = items
        isCut = cut
        notify()
    }

    func remove(_ item: FileLocation) {
        items.removeAll { $0 == item }
        if items.isEmpty { clear() } else { notify() }
    }

    func clear() {
        revision = UUID()
        items = []
        isCut = false
        notify()
    }

    func beginPaste() -> Paste? {
        guard !isEmpty, !isPasting else { return nil }
        let paste = Paste(revision: revision, items: items)
        activePaste = paste
        notify()
        return paste
    }

    func finishPaste(_ paste: Paste, moved: Bool) {
        guard let active = activePaste, active.id == paste.id else { return }
        activePaste = nil
        if revision == paste.revision, moved {
            clear()
            return
        }
        notify()
    }

    private func notify() { NotificationCenter.default.post(name: .filaClipboardChanged, object: self) }
}
