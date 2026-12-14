import FilaCore
import SnapKit
import Then
import UIKit

final class ApplicationListViewController: BackendListViewController<InstalledApp>, TabContentDecorationSource {
    private let backend: ApplicationBackend
    private var filter = ""
    private var pullRequested = false
    private var becameActive: NSObjectProtocol?
    private let cell = UICollectionView.CellRegistration<BackendRowCell, InstalledApp> { cell, _, app in
        cell.configure(name: app.name, detail: app.bundleIdentifier, image: ApplicationArtworkCache.shared.placeholder)
        cell.showApplicationIcon(app.bundleIdentifier, artwork: ApplicationArtworkCache.shared)
    }
    private var bundle: Bundle { ApplicationBackend.bundle }

    init(backend: ApplicationBackend) {
        self.backend = backend
        super.init()
        title = String(localized: "Applications", bundle: bundle)
        trailingNavigationItems = [arrangementItem]
    }

    deinit {
        if let becameActive { NotificationCenter.default.removeObserver(becameActive) }
    }

    var rootCrumb: PathBarView.Crumb {
        PathBarView.Crumb(
            title: title ?? String(localized: "Applications", bundle: bundle),
            target: backend.id.rawValue,
            icon: BackendScreens.shell?.rootArtwork(for: backend.root),
        )
    }

    func decorationCrumbs(for _: TabContentViewController) -> [PathBarView.Crumb] { [rootCrumb] }
    func tabContent(_: TabContentViewController, didSelectDecorationCrumb _: PathBarView.Crumb) {}

    private lazy var arrangementItem = UIBarButtonItem(
        image: UIImage(systemName: "line.3.horizontal.decrease.circle"),
        menu: UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] done in done(self?.arrangementElements() ?? []) },
            settingsMenuElement,
        ]),
    ).then {
        $0.accessibilityLabel = String(localized: "Sort and Filter", bundle: bundle)
        if #available(iOS 26.0, *) {
            $0.identifier = "arrangement"
            $0.sharesBackground = false
        }
    }

    private func arrangementElements() -> [UIMenuElement] {
        let sorts = AppSort.allCases.map { sort in
            let name = sort == .name ? String(localized: "Name", bundle: bundle) : String(localized: "Bundle Identifier", bundle: bundle)
            return UIAction(title: name, state: backend.sort == sort ? .on : .off) { [weak self] _ in
                self?.backend.sort = sort
                self?.rearrange(animated: true)
            }
        }
        let scopes = AppScope.allCases.map { scope in
            let (name, symbol): (String, String) = switch scope {
            case .all: (String(localized: "All Apps", bundle: bundle), "square.grid.2x2")
            case .user: (String(localized: "User Apps", bundle: bundle), "person")
            case .system: (String(localized: "System Apps", bundle: bundle), "gearshape")
            }
            return UIAction(title: name, image: UIImage(systemName: symbol), state: backend.scope == scope ? .on : .off) { [weak self] _ in
                self?.backend.scope = scope
                self?.rearrange(animated: true)
            }
        }
        return [
            UIMenu(title: String(localized: "Sort By", bundle: bundle), options: .displayInline, children: sorts),
            UIMenu(title: String(localized: "Applications", bundle: bundle), options: [.displayInline, .singleSelection], children: scopes),
        ]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        definesPresentationContext = true
        installSearch(UISearchController(searchResultsController: nil).then {
            $0.searchResultsUpdater = self
            $0.obscuresBackgroundDuringPresentation = false
            $0.hidesNavigationBarDuringPresentation = false
        })
        collectionView.delegate = self
        collectionView.keyboardDismissMode = .onDrag
        becameActive = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.backend.catalogChanged() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true {
            navigationItem.searchController?.isActive = false
        }
    }

    // MARK: - List hooks

    override func makeCell(_ collectionView: UICollectionView, at indexPath: IndexPath, for item: InstalledApp) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: item)
    }

    override func load() -> AsyncThrowingStream<[InstalledApp], Error> {
        let backend = backend
        let refresh = pullRequested
        pullRequested = false
        return AsyncThrowingStream { continuation in
            let task = Task {
                await continuation.yield(backend.applications(refresh: refresh))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    override func refreshRequested() {
        pullRequested = true
        reload()
    }

    override func changes() async throws -> AsyncThrowingStream<Void, Error>? {
        let hints = backend.changes()
        return AsyncThrowingStream { continuation in
            let task = Task {
                for await _ in hints { continuation.yield(()) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    override func arrange(_ items: [InstalledApp]) -> [InstalledApp] {
        let needle = filter.lowercased()
        let matching = items.filter { app in
            backend.scope.includes(app)
                && (needle.isEmpty || app.name.lowercased().contains(needle) || app.bundleIdentifier.lowercased().contains(needle))
        }
        return switch backend.sort {
        case .name: matching.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .identifier: matching.sorted { $0.bundleIdentifier.localizedStandardCompare($1.bundleIdentifier) == .orderedAscending }
        }
    }

    override var statusContent: StatusView.Content? {
        guard visible.isEmpty else { return nil }
        if isLoading, items.isEmpty {
            return .loading(String(localized: "Loading Installed Apps…", bundle: bundle))
        }
        guard items.isEmpty else {
            return .message(
                symbol: "magnifyingglass",
                title: String(localized: "No Matches", bundle: bundle),
                detail: filter.isEmpty
                    ? String(localized: "No apps match this filter. Choose All Apps, User Apps, or System Apps.", bundle: bundle)
                    : String(localized: "No apps match “\(filter)”. Try a different search.", bundle: bundle),
            )
        }
        if !backend.isEnabled {
            return .message(
                symbol: "questionmark.app.dashed",
                title: String(localized: "Applications Unavailable", bundle: bundle),
                detail: String(localized: "Fila cannot see other apps on this device.", bundle: bundle),
            )
        }
        return .message(
            symbol: "questionmark.app.dashed",
            title: String(localized: "Unable to List Apps", bundle: bundle),
            detail: String(localized: "Fila could not read the list of installed apps. Pull down to refresh.", bundle: bundle),
        )
    }
}

extension ApplicationListViewController: UISearchResultsUpdating {
    func updateSearchResults(for searchController: UISearchController) {
        filter = searchController.searchBar.text ?? ""
        rearrange(animated: false)
    }
}

extension ApplicationListViewController: UICollectionViewDelegate {
    func collectionView(_: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let app = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            let locations = app.locations.map { location in
                UIAction(
                    title: ApplicationDetailViewController.title(of: location),
                    image: BackendScreens.shell?.fileIcon(named: location.path, isDirectory: true),
                ) { [weak self] _ in
                    guard let self, let navigation = navigationController, navigation.topViewController === self,
                          let browser = browser(for: location.path) else { return }
                    let detail = ApplicationDetailViewController(app: app, backend: backend, root: rootCrumb)
                    Task { [weak self] in
                        if let content = browser as? PreparableContent {
                            await content.prepare(within: FilaUI.preparationBudget)
                        }
                        guard let self, navigation.topViewController === self else { return }
                        navigation.pushViewController(detail, animated: false)
                        navigation.pushViewController(browser, animated: true)
                    }
                }
            }
            let copy = UIAction(
                title: String(localized: "Copy Bundle Identifier", bundle: self?.bundle ?? .main),
                image: UIImage(systemName: "doc.on.doc"),
            ) { _ in UIPasteboard.general.string = app.bundleIdentifier }
            return UIMenu(title: app.name, children: [
                UIMenu(options: .displayInline, children: locations),
                UIMenu(options: .displayInline, children: [copy]),
            ])
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let app = dataSource.itemIdentifier(for: indexPath) else { return }
        navigationController?.pushViewController(ApplicationDetailViewController(app: app, backend: backend, root: rootCrumb), animated: true)
    }

    func browser(for path: String) -> UIViewController? {
        guard let location = backend.local.servicePath(forAbsolute: path) else { return nil }
        return BackendScreens.shell?.browser(for: BackendLocation(backend: backend.local.id, item: location.description))
    }
}
