import AlertController
import FilaBackendKit
import FilaBackendUI
import FilaProtocol
import SnapKit
import Then
import UIKit

final class SidebarViewController: UIViewController {
    private enum Section: Int {
        case places, connections, favorites, mounts, recents

        var title: String? {
            switch self {
            case .places: String(localized: "Places")
            case .connections: String(localized: "Servers")
            case .favorites: String(localized: "Favorites")
            case .mounts: String(localized: "Mount Points")
            case .recents: String(localized: "Recents")
            }
        }
    }

    private enum Item: Hashable {
        case header(Section)
        case place(SidebarPlace)
        case favorite(String)
        case catalog(BackendID)
        case recent(String)
        case mount(String)
        case connection(BackendID)
    }

    private let session = FileSession.shared
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private var recentItems: [String: (image: UIImage?, name: String?, isDirectory: Bool)] = [:]
    private var recentsDecoratedWithApplications = SystemCapabilities.showsApplications
    private var recentImageTask: Task<Void, Never>?
    private var rebuildGeneration = UUID()
    private var isApplyingSnapshot = false
    private var openTask: Task<Void, Never>?
    private var sidebarTask: Task<Void, Never>?
    private var mounts: [MountPoint] = []
    private var mountTask: Task<Void, Never>?
    private var columnToggle: UIBarButtonItem?

    private lazy var settingsItem = UIBarButtonItem.icon(systemName: "gearshape", label: String(localized: "Settings")) { [weak self] in
        self?.shell?.presentSettings()
    }
    private lazy var doneItem = UIBarButtonItem.icon(systemName: "checkmark", label: String(localized: "Close")) { [weak self] in
        self?.dismiss(animated: true)
    }
    private lazy var tasksItem = UIBarButtonItem.icon(systemName: "tray.and.arrow.down.fill", label: String(localized: "Tasks")) { [weak self] in
        self?.presentTasks()
    }

    init() { super.init(nibName: nil, bundle: nil) }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    deinit {
        recentImageTask?.cancel()
        openTask?.cancel()
        mountTask?.cancel()
        sidebarTask?.cancel()
    }

    func setColumnToggle(_ item: UIBarButtonItem?, animated: Bool = false) {
        guard columnToggle !== item else { return }
        columnToggle = item
        updateBarButtons(animated: animated)
    }

    private func updateBarButtons(animated: Bool = false) {
        let running = session.operations.operations.filter(\.isRunning).count
        tasksItem.accessibilityValue = running > 0 ? String(localized: "\(running) in progress") : nil
        let presented = presentingViewController != nil
        title = presented ? String(localized: "Go") : String(localized: "Places")
        let leading = presented ? nil : settingsItem
        if navigationItem.leftBarButtonItem !== leading { navigationItem.leftBarButtonItem = leading }
        let items = [columnToggle ?? (presented ? doneItem : nil), running > 0 ? tasksItem : nil].compactMap(\.self)
        if (navigationItem.rightBarButtonItems ?? []) != items {
            navigationItem.setRightBarButtonItems(items, animated: animated)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateBarButtons()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        installModalDoneButton()

        let layout = UICollectionViewCompositionalLayout { [weak self] section, environment in
            guard let self, let sections = dataSource?.snapshot().sectionIdentifiers,
                  sections.indices.contains(section) else { return nil }
            let configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped).with {
                $0.headerMode = sections[section].title == nil ? .none : .firstItemInSection
                $0.trailingSwipeActionsConfigurationProvider = { [weak self] in self?.swipeActions(at: $0) }
            }
            let layout = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            if section == 0 { layout.contentInsets.top = 0 }
            return layout
        }
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.delegate = self
        view.addSubview(collectionView)
        collectionView.snp.makeConstraints { $0.edges.equalToSuperview() }

        buildDataSource()
        sidebarTask = Task { [weak self] in
            for await _ in BackendComposition.sidebar.updates() {
                guard let self, !Task.isCancelled else { return }
                rebuild()
            }
        }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(operationsChanged), name: .filaOperationsChanged, object: nil)
        nc.addObserver(self, selector: #selector(rebuild), name: .filaPreferencesChanged, object: nil)
        nc.addObserver(self, selector: #selector(trashStateChanged), name: FileSession.trashStateChanged, object: nil)
        nc.addObserver(self, selector: #selector(loadMounts), name: UIApplication.didBecomeActiveNotification, object: nil)
        rebuild()
        Task { [weak self] in
            await FileSession.shared.ready()
            self?.rebuild()
            self?.session.refreshTrashState()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        loadRecentImages(refresh: true)
        session.refreshTrashState()
        loadMounts()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        recentImageTask?.cancel()
        mountTask?.cancel()
        openTask?.cancel()
    }

    @objc private func loadMounts() {
        guard viewIfLoaded?.window != nil else { return }
        mountTask?.cancel()
        mountTask = Task { [weak self, session] in
            let hello = await session.ready()
            guard !Task.isCancelled, hello.backend != .local(reach: .container) else { return }
            do {
                let mounts = try await session.perform(retryOnDisconnect: true) { try await $0.mountPoints() }
                guard let self, !Task.isCancelled else { return }
                // Deduplicate overlapping mount paths, keeping the topmost (last) mount.
                var seen: Set<String> = []
                self.mounts = Array(mounts.reversed().filter { seen.insert($0.path).inserted }.reversed())
                rebuild()
            } catch {}
        }
    }

    @objc private func operationsChanged() { updateBarButtons() }

    @objc private func trashStateChanged() {
        for item in dataSource.snapshot().itemIdentifiers {
            guard case let .place(place) = item, FileActions.isTrash(place.path),
                  let index = dataSource.indexPath(for: item),
                  let cell = collectionView.cellForItem(at: index) as? IconRowCell else { continue }
            configure(cell, for: item)
        }
    }

    private func buildDataSource() {
        let row = UICollectionView.CellRegistration<IconRowCell, Item> { [weak self] cell, _, item in
            self?.configure(cell, for: item)
            cell.configurationUpdateHandler = { cell, state in
                var background = UIBackgroundConfiguration.listGroupedCell().updated(for: state)
                if state.isSelected || state.isHighlighted {
                    background.backgroundColorTransformer = nil
                    background.backgroundColor = UIColor.tintColor.withAlphaComponent(FilaUI.selectionTintAlpha)
                }
                cell.backgroundConfiguration = background
            }
        }
        let header = UICollectionView.CellRegistration<UICollectionViewListCell, Section> { cell, _, section in
            var content = UIListContentConfiguration.sidebarHeader()
            content.text = section.title
            cell.contentConfiguration = content
            cell.accessories = [.outlineDisclosure(options: .init(style: .header))]
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collection, indexPath, item in
            if case let .header(section) = item {
                return collection.dequeueConfiguredReusableCell(using: header, for: indexPath, item: section)
            }
            return collection.dequeueConfiguredReusableCell(using: row, for: indexPath, item: item)
        }
    }

    private func configure(_ cell: IconRowCell, for item: Item) {
        var name: String, image: UIImage?, color: UIColor = .label
        switch item {
        case .header: return
        case let .place(place):
            name = place.title
            let icon = FileActions.isTrash(place.path) && !session.trashHasItems ? .artwork("trash-empty") : place.icon
            image = FilePresentation.image(for: icon)
        case let .favorite(path):
            let fallback = path == "/" ? "/" : URL(fileURLWithPath: path).lastPathComponent
            image = recentItems[path]?.image ?? FilePresentation.image(kind: .directory, name: fallback)
            if let custom = session.favoriteName(for: path) {
                name = custom
            } else if let displayName = recentItems[path]?.name {
                name = displayName
                color = .systemBrown
            } else {
                name = fallback
            }
        case let .recent(path):
            name = path == "/" ? "/" : URL(fileURLWithPath: path).lastPathComponent
            image = recentItems[path]?.image ?? FilePresentation.image(kind: .directory, name: name)
            if let displayName = recentItems[path]?.name {
                name = displayName
                color = .systemBrown
            }
        case let .mount(path):
            guard mounts.contains(where: { $0.path == path }) else { return }
            name = path == "/" ? String(localized: "Root") : (path as NSString).lastPathComponent
            image = UIImage(named: "FileIcons/drive-internal")?.withRenderingMode(.alwaysOriginal)
        case let .catalog(id), let .connection(id):
            guard let root = BackendComposition.registry.backend(id)?.root else { return }
            name = root.displayName
            image = SidebarLocation.image(for: root)
        }
        cell.configure(name: name, image: image, nameColor: color, tintColor: .tintColor)
        if case .favorite = item { cell.showFavoriteBadge() }
        if case let .mount(path) = item, mounts.first(where: { $0.path == path })?.isReadOnly == true {
            cell.showReadOnlyBadge()
            cell.accessibilityLabel = [cell.accessibilityLabel, String(localized: "Read Only")].compactMap(\.self).joined(separator: ", ")
        }
    }

    private var presets: [Item] {
        SidebarLocation.orderedDestinations.map {
            switch $0 {
            case let .directory(place): .place(place)
            case let .catalog(root): .catalog(root.location.backend)
            }
        }
    }

    @objc private func rebuild() {
        let generation = UUID()
        rebuildGeneration = generation
        recentImageTask?.cancel()
        guard !isApplyingSnapshot else { return }
        isApplyingSnapshot = true
        updateBarButtons()
        let recents = session.recentPaths(limit: 8)
        let favorites = session.favoritePaths
        if recentsDecoratedWithApplications != SystemCapabilities.showsApplications {
            recentsDecoratedWithApplications = SystemCapabilities.showsApplications
            recentItems = [:]
        }
        recentItems = recentItems.filter { recents.contains($0.key) || favorites.contains($0.key) }
        let sections: [(Section, [Item])] = [
            (.places, presets),
            (.connections, SidebarLocation.servers.map { .connection($0.location.backend) }),
            (.favorites, favorites.filter { recentItems[$0]?.isDirectory == true }.map(Item.favorite)),
            (.mounts, mounts.map { .mount($0.path) }),
            (.recents, recents.filter { recentItems[$0]?.isDirectory == true }.map(Item.recent)),
        ].filter { !$0.1.isEmpty }

        let previous = dataSource.snapshot()
        let collapsed = Set(previous.sectionIdentifiers.filter { section in
            let outline = dataSource.snapshot(for: section)
            let header = Item.header(section)
            return section.title != nil && outline.items.contains(header) && !outline.isExpanded(header)
        })
        var snapshot = previous
        snapshot.deleteSections(previous.sectionIdentifiers.filter { old in !sections.contains { $0.0 == old } })
        for (index, entry) in sections.enumerated() where !snapshot.sectionIdentifiers.contains(entry.0) {
            if index < snapshot.sectionIdentifiers.count {
                snapshot.insertSections([entry.0], beforeSection: snapshot.sectionIdentifiers[index])
            } else {
                snapshot.appendSections([entry.0])
            }
        }
        let animate = view.window != nil && !previous.sectionIdentifiers.isEmpty && !UIAccessibility.isReduceMotionEnabled
        let outlines = sections.map { section, items in
            var outline = NSDiffableDataSourceSectionSnapshot<Item>()
            if section.title != nil {
                let header = Item.header(section)
                outline.append([header])
                outline.append(items, to: header)
                if !collapsed.contains(section) { outline.expand([header]) }
            } else {
                outline.append(items)
            }
            return (section, outline)
        }
        if snapshot.sectionIdentifiers != previous.sectionIdentifiers {
            dataSource.apply(snapshot, animatingDifferences: animate) { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.applyOutlines(outlines, at: 0, generation: generation, animated: animate)
                }
            }
        } else {
            applyOutlines(outlines, at: 0, generation: generation, animated: animate)
        }
    }

    private func applyOutlines(
        _ outlines: [(Section, NSDiffableDataSourceSectionSnapshot<Item>)],
        at start: Int,
        generation: UUID,
        animated: Bool,
    ) {
        guard rebuildGeneration == generation else {
            isApplyingSnapshot = false
            rebuild()
            return
        }
        for index in start ..< outlines.count {
            let (section, outline) = outlines[index]
            guard dataSource.snapshot(for: section).items != outline.items else { continue }
            dataSource.apply(outline, to: section, animatingDifferences: animated) { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.applyOutlines(outlines, at: index + 1, generation: generation, animated: animated)
                }
            }
            return
        }
        isApplyingSnapshot = false
        // Refresh visible rows in place; re-applying the flat snapshot would lose disclosure state.
        for indexPath in collectionView.indexPathsForVisibleItems {
            if let item = dataSource.itemIdentifier(for: indexPath),
               let cell = collectionView.cellForItem(at: indexPath) as? IconRowCell
            {
                configure(cell, for: item)
            }
        }
        loadRecentImages()
    }

    private func loadRecentImages(refresh: Bool = false) {
        recentImageTask?.cancel()
        guard !isApplyingSnapshot, viewIfLoaded?.window != nil else { return }
        let paths = (session.favoritePaths + session.recentPaths(limit: 8)).filter { refresh || recentItems[$0] == nil }
        guard !paths.isEmpty else { return }
        recentImageTask = Task { [weak self, session] in
            let decoration = await SystemCapabilities.applications?.decorationLookup() ?? { _ in nil }
            var loaded = Set<String>(), didLoad = false
            for path in paths where loaded.insert(path).inserted {
                guard !Task.isCancelled else { return }
                guard let details = try? await session.perform(retryOnDisconnect: true, { try await $0.details(of: path) }) else { continue }
                guard !Task.isCancelled else { return }
                let node = details.node
                let presentation = decoration(path)
                var image = FilePresentation.image(for: node)
                if let identifier = presentation?.applicationIdentifier, let artwork = SystemCapabilities.applicationArtwork {
                    image = await artwork.icon(for: identifier)
                }
                guard let self, !Task.isCancelled else { return }
                self.recentItems[path] = (image, presentation?.name, node.isNavigable)
                didLoad = true
            }
            if didLoad, !Task.isCancelled { self?.rebuild() }
        }
    }

    private func openRecent(_ path: String) {
        openTask = Task { [weak self, session] in
            do {
                let details = try await session.perform(retryOnDisconnect: true) { try await $0.details(of: path) }
                guard let self, !Task.isCancelled, viewIfLoaded?.window != nil,
                      navigationController?.topViewController === self, let shell else { return }
                if details.node.isNavigable { shell.open(path) } else { session.forgetVisit(path) }
            } catch let failure as FilaFailure {
                guard let self, !Task.isCancelled, self.viewIfLoaded?.window != nil,
                      self.navigationController?.topViewController === self else { return }
                if failure.code == .notFound || failure.systemError == ENOENT {
                    session.forgetVisit(path)
                    Toast.show(String(localized: "Removed from Recents"))
                    return
                }
                self.report(failure)
            } catch {}
        }
    }

    private func presentTasks() {
        guard presentedViewController == nil else { return }
        let tasks = TransfersViewController(center: session.operations)
        let navigation = UINavigationController(rootViewController: tasks)
        tasks.navigationItem.leftBarButtonItem = UIBarButtonItem.icon(systemName: "xmark", label: String(localized: "Close")) { [weak navigation] in
            navigation?.dismiss(animated: true)
        }
        presentAsSheet(navigation)
    }

    private func swipeActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        switch dataSource.itemIdentifier(for: indexPath) {
        case let .favorite(path):
            let remove = UIContextualAction(style: .destructive, title: String(localized: "Remove")) { [session] _, _, done in
                session.toggleFavorite(path)
                done(true)
            }
            let rename = UIContextualAction(style: .normal, title: String(localized: "Rename")) { [weak self] _, _, done in
                done(true)
                self?.promptRenameFavorite(path)
            }
            rename.backgroundColor = .systemBlue
            return UISwipeActionsConfiguration(actions: [remove, rename])
        case let .place(place) where FileActions.isTrash(place.path) && session.trashHasItems:
            let empty = UIContextualAction(style: .destructive, title: String(localized: "Empty Trash")) { [weak self] _, _, done in
                done(true)
                guard let self else { return }
                FileActions(presenter: self, directory: place.path).emptyTrash()
            }
            empty.image = UIImage(systemName: "trash")
            return UISwipeActionsConfiguration(actions: [empty])
        default:
            return nil
        }
    }

    private func promptRenameFavorite(_ path: String) {
        let fallback = recentItems[path]?.name ?? (path == "/" ? "/" : URL(fileURLWithPath: path).lastPathComponent)
        let current = session.favoriteName(for: path) ?? fallback
        let alert = AlertInputViewController(
            title: String.LocalizationValue("Rename Favorite"),
            message: String.LocalizationValue("Enter a custom display name for this favorite. This does not rename the folder on disk."),
            placeholder: String.LocalizationValue("Display name"),
            text: current,
            doneButtonText: String.LocalizationValue("Save"),
        ) { [session] text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            session.setFavoriteName(trimmed.isEmpty ? nil : trimmed, for: path)
        }
        present(alert, animated: true)
    }
}

extension SidebarViewController: UICollectionViewDelegate {
    func collectionView(
        _: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        switch dataSource.itemIdentifier(for: indexPath) {
        case let .place(place) where FileActions.isTrash(place.path):
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                guard let self else { return nil }
                let open = [
                    UIAction(title: String(localized: "Open in New Tab"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                        self?.shell?.openInNewTab(place.path)
                    },
                ]
                let destructive = [
                    UIAction(
                        title: String(localized: "Empty Trash"),
                        image: UIImage(systemName: "trash"),
                        attributes: session.trashHasItems ? .destructive : [.destructive, .disabled]
                    ) { [weak self] _ in
                        guard let self else { return }
                        FileActions(presenter: self, directory: place.path).emptyTrash()
                    },
                ]
                return UIMenu(title: place.title, children: FilaMenu.groups(open, destructive))
            }
        case let .favorite(path):
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                guard let self else { return nil }
                let fallback = recentItems[path]?.name ?? (path == "/" ? "/" : URL(fileURLWithPath: path).lastPathComponent)
                let displayName = session.favoriteName(for: path) ?? fallback
                let open = [
                    UIAction(title: String(localized: "Open in New Tab"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                        self?.shell?.openInNewTab(path)
                    },
                ]
                var editing: [UIMenuElement] = [
                    UIAction(title: String(localized: "Rename…"), image: UIImage(systemName: "pencil")) { [weak self] _ in
                        self?.promptRenameFavorite(path)
                    },
                ]
                if session.favoriteName(for: path) != nil {
                    editing.append(UIAction(
                        title: String(localized: "Reset Name"),
                        image: UIImage(systemName: "arrow.uturn.backward")
                    ) { [session] _ in
                        session.setFavoriteName(nil, for: path)
                    })
                }
                let destructive: [UIMenuElement] = [
                    UIAction(
                        title: String(localized: "Remove from Favorites"),
                        image: UIImage(systemName: "star.slash"),
                        attributes: .destructive
                    ) { [session] _ in
                        session.toggleFavorite(path)
                    },
                ]
                return UIMenu(title: displayName, children: FilaMenu.groups(open, editing, destructive))
            }
        default:
            return nil
        }
    }
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        if case .header = item {
            collectionView.deselectItem(at: indexPath, animated: false)
            return
        }
        openTask?.cancel()
        switch item {
        case .header: break
        case let .place(place): open(place.path)
        case let .favorite(path), let .mount(path): open(path)
        case let .recent(path): openRecent(path)
        case let .catalog(id), let .connection(id):
            if let screen = SidebarLocation.screen(for: .root(of: id)) { shell?.replace(screen) }
        }
    }

    private func open(_ path: String) {
        openTask = Task { [weak self] in
            await FileSession.shared.ready()
            guard !Task.isCancelled else { return }
            self?.shell?.open(path)
        }
    }
}
