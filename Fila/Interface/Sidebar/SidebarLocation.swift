import FilaBackendKit
import FilaClient
import Foundation
import UIKit

struct SidebarPlace: Hashable {
    let backend: BackendID
    let id: String
    let path: String
    let title: String
    let icon: FilePresentation.Icon
    var isReadOnly = false

    @MainActor
    init(_ row: SidebarRow, in backend: LocalFileBackend, besideBootstrapHome: Bool = false) {
        self.backend = backend.id
        id = row.id
        path = row.path.map(backend.absolutePath) ?? backend.rootPath
        switch row.kind {
        case .root:
            title = String(localized: "Root")
            icon = .artwork("drive-internal")
        case .home:
            if row.id == LocalFileBackend.placeID(.root) { title = String(localized: "Home") }
            else if besideBootstrapHome { title = String(localized: "Mobile (System)") }
            else { title = String(localized: "Mobile") }
            icon = .artwork("home")
        case .bootstrapHome:
            title = String(localized: "Mobile (Bootstrap)")
            icon = .artwork("home")
        case .bootstrap:
            title = String(localized: "Bootstrap")
            icon = .artwork("bootstrap")
        case .pictures:
            title = String(localized: "Pictures")
            icon = .artwork("pictures")
        case .inbox:
            title = String(localized: "Inbox")
            icon = .artwork("inbox")
        case .trash:
            title = String(localized: "Trash")
            icon = .artwork("trash")
        case let .mount(readOnly):
            title = (path as NSString).lastPathComponent
            icon = .artwork("drive-internal")
            isReadOnly = readOnly
        case .favorite:
            title = (path as NSString).lastPathComponent
            icon = .artwork("folder")
        case let .named(name):
            title = name
            icon = .artwork("folder")
        }
    }
}

enum SidebarLocation {
    enum Destination {
        case directory(SidebarPlace)
        case catalog(BackendRoot)
    }

    @MainActor static var orderedDestinations: [Destination] {
        let local = FileSession.shared.local
        let rows = Dictionary(
            uniqueKeysWithValues: BackendComposition.sidebar.contribution(of: local.id).places.map { ($0.id, $0) },
        )
        let bootstrapHome = rows[LocalFileBackend.bootstrapHomeID]
        return local.orderedPresets.filter(local.isPresetEnabled).flatMap { preset -> [Destination] in
            switch preset {
            case .applications: [catalog(.applications)].compactMap(\.self)
            case .music: [catalog(.musicLibrary)].compactMap(\.self)
            case .mobile:
                [
                    rows[LocalFileBackend.placeID(preset)].map { SidebarPlace($0, in: local, besideBootstrapHome: bootstrapHome != nil) },
                    bootstrapHome.map { SidebarPlace($0, in: local) },
                ].compactMap(\.self).map(Destination.directory)
            default:
                [rows[LocalFileBackend.placeID(preset)]].compactMap(\.self).map { .directory(SidebarPlace($0, in: local)) }
            }
        }
    }

    @MainActor static var servers: [BackendRoot] {
        let local = FileSession.shared.local.id
        return BackendComposition.registry.backends
            .filter { $0 is any FileBackend && $0.root.kind == .filesystem && $0.id != local }
            .map(\.root)
    }

    @MainActor private static func catalog(_ id: BackendID) -> Destination? {
        guard let backend = BackendComposition.registry.backend(id),
              BackendComposition.sidebar.contribution(of: id).places.contains(where: { $0.kind == .root })
        else { return nil }
        return .catalog(backend.root)
    }

    @MainActor static func screen(for location: BackendLocation) -> UIViewController? {
        BackendComposition.registry.screen(for: location) as? UIViewController
    }

    @MainActor static func image(for root: BackendRoot) -> UIImage? {
        FilePresentation.image(for: .artwork(root.artworkName)) ?? FilePresentation.image(for: .artwork("folder"))
    }
}
