import FilaBackendKit
import FilaBackendUI
import UIKit

@MainActor
enum FilaMenu {
    static func groups(_ groups: [UIMenuElement]...) -> [UIMenuElement] {
        groups.filter { !$0.isEmpty }.map { UIMenu(options: .displayInline, children: $0) }
    }

    static func destinations(
        goToPath: @escaping () -> Void,
        open: @escaping (String) -> Void,
        openLocation: ((BackendLocation) -> Void)?,
    ) -> [UIMenuElement] {
        let path: [UIMenuElement] = FileSession.shared.hello?.backend == .local(reach: .container)
            ? []
            : [UIAction(title: String(localized: "Go to Path…")) { _ in goToPath() }]
        return groups(sidebar(open: open, openLocation: openLocation), path)
    }

    static func sidebar(
        attributes: UIMenuElement.Attributes = [],
        open: @escaping (String) -> Void,
        openLocation: ((BackendLocation) -> Void)?,
    ) -> [UIMenuElement] {
        let places = placeActions(attributes: attributes, open: open, openLocation: openLocation)
        let servers = SidebarLocation.servers.compactMap { root($0, attributes: attributes, openLocation: openLocation) }
        func submenu(_ title: String, _ actions: [UIAction]) -> [UIMenu] {
            actions.isEmpty ? [] : [UIMenu(
                title: title,
                image: compositeIcon(actions.compactMap(\.image)) ?? FilePresentation.image(for: .artwork("folder")),
                children: actions,
            )]
        }
        return submenu(String(localized: "Places"), places)
            + submenu(String(localized: "Servers"), servers)
            + collections(attributes: attributes, open: open)
    }

    static func placeActions(
        attributes: UIMenuElement.Attributes = [],
        open: @escaping (String) -> Void,
        openLocation: ((BackendLocation) -> Void)?,
    ) -> [UIAction] {
        SidebarLocation.orderedDestinations.compactMap { destination in
            switch destination {
            case let .directory(place):
                UIAction(
                    title: place.title,
                    subtitle: place.isReadOnly ? String(localized: "Read Only") : "",
                    image: FilePresentation.image(for: place.icon),
                    attributes: attributes,
                ) { _ in open(place.path) }
            case let .catalog(catalog):
                root(catalog, attributes: attributes, openLocation: openLocation)
            }
        }
    }

    private static func root(
        _ root: BackendRoot,
        attributes: UIMenuElement.Attributes,
        openLocation: ((BackendLocation) -> Void)?,
    ) -> UIAction? {
        openLocation.map { openLocation in
            UIAction(title: root.displayName, image: SidebarLocation.image(for: root), attributes: attributes) { _ in
                openLocation(root.location)
            }
        }
    }

    private static func compositeIcon(_ pictures: [UIImage]) -> UIImage? {
        guard !pictures.isEmpty else { return nil }
        let columns = pictures.count == 1 ? 1 : pictures.count >= 9 ? 3 : 2
        let side: CGFloat = 40, inset: CGFloat = 3, gap: CGFloat = 2
        let cell = (side - 2 * inset - CGFloat(columns - 1) * gap) / CGFloat(columns)
        let tile = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(size: tile.size).image { _ in
            UIColor.secondarySystemFill.setFill()
            UIBezierPath(roundedRect: tile, cornerRadius: side * 0.22).fill()
            for (index, picture) in pictures.prefix(columns * columns).enumerated() {
                let box = CGRect(
                    x: inset + CGFloat(index % columns) * (cell + gap),
                    y: inset + CGFloat(index / columns) * (cell + gap),
                    width: cell, height: cell,
                )
                let scale = min(box.width / max(picture.size.width, 1), box.height / max(picture.size.height, 1))
                let size = CGSize(width: picture.size.width * scale, height: picture.size.height * scale)
                picture.draw(in: CGRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height))
            }
        }.withRenderingMode(.alwaysOriginal)
    }

    static func favoriteItems(attributes: UIMenuElement.Attributes = [], open: @escaping (String) -> Void) -> UIDeferredMenuElement {
        folders({ FileSession.shared.favoritePaths }, usesFavoriteNames: true, attributes: attributes, open: open)
    }

    private static func folders(
        _ paths: @escaping @MainActor () -> [String],
        usesFavoriteNames: Bool = false,
        attributes: UIMenuElement.Attributes,
        open: @escaping (String) -> Void,
    ) -> UIDeferredMenuElement {
        UIDeferredMenuElement.uncached { completion in
            Task { @MainActor in
                let session = FileSession.shared
                await session.ready()
                let decoration = await SystemCapabilities.applications?.decorationLookup() ?? { _ in nil }
                var actions: [UIMenuElement] = []
                for path in paths() {
                    guard let details = try? await session.perform({ try await $0.details(of: path) }),
                          details.node.isNavigable else { continue }
                    let presentation = decoration(path)
                    var image = FilePresentation.image(for: details.node)
                    if let identifier = presentation?.applicationIdentifier, let artwork = SystemCapabilities.applicationArtwork {
                        image = await artwork.icon(for: identifier) ?? image
                    }
                    let customName = usesFavoriteNames ? session.favoriteName(for: path) : nil
                    let name = customName ?? presentation?.name ?? (path == "/" ? "/" : (path as NSString).lastPathComponent)
                    actions.append(UIAction(title: name, subtitle: path, image: image, attributes: attributes) { _ in open(path) })
                }
                completion(actions)
            }
        }
    }

    static func collections(attributes: UIMenuElement.Attributes = [], open: @escaping (String) -> Void) -> [UIMenu] {
        let session = FileSession.shared
        let folder = FilePresentation.image(for: .artwork("folder"))
        let drive = FilePresentation.image(for: .artwork("drive-internal"))
        let folderIcon: (String) -> UIImage? = { FilePresentation.image(kind: .directory, name: ($0 as NSString).lastPathComponent) }
        let mounts = UIDeferredMenuElement.uncached { completion in
            Task { @MainActor in
                let mounts = await (try? FileSession.shared.perform { try await $0.mountPoints() }) ?? []
                completion(mounts.map { mount in
                    let name = mount.path == "/" ? String(localized: "Root") : (mount.path as NSString).lastPathComponent
                    return UIAction(title: name, subtitle: mount.path, image: drive, attributes: attributes) { _ in open(mount.path) }
                })
            }
        }
        var menus: [UIMenu] = []
        let favorites = session.favoritePaths
        if !favorites.isEmpty {
            menus.append(UIMenu(
                title: String(localized: "Favorites"),
                image: compositeIcon(favorites.compactMap(folderIcon)) ?? folder,
                children: [favoriteItems(attributes: attributes, open: open)],
            ))
        }
        if let backend = session.hello?.backend, backend != .local(reach: .container) {
            menus.append(UIMenu(
                title: String(localized: "Mount Points"),
                image: compositeIcon(Array(repeating: drive, count: 4).compactMap(\.self)) ?? drive,
                children: [mounts],
            ))
        }
        let recents = session.recentPaths(limit: 8)
        if !recents.isEmpty {
            menus.append(UIMenu(
                title: String(localized: "Recents"),
                image: compositeIcon(recents.compactMap(folderIcon)) ?? folder,
                children: [folders({ recents }, attributes: attributes, open: open)],
            ))
        }
        return menus
    }

    static func selection(title: String, actions: [UIAction]) -> UIMenu {
        var options: UIMenu.Options = [.displayInline, .singleSelection]
        if #available(iOS 17.0, *) { options.insert(.displayAsPalette) }
        return UIMenu(title: title, options: options, children: actions)
    }
}
