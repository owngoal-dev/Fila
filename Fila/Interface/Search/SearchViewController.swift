import FilaBackendUI
import FilaProtocol
import SnapKit
import Then
import UIKit

final class SearchViewController: TabContentViewController {
    enum Scope { case folder, subfolders }

    private let root: String
    private let session = FileSession.shared
    private let initialQuery: String?
    private var scope: Scope
    private var folderEntries: [FileNode]?
    private var loadingFolderEntries: [FileNode] = []
    private var searchID = UUID()
    private var renderedQuery: String?
    private var renderedScope: Scope?
    private var renderedCompactLayout = AppPreferences.shared.usesCompactLayout
    private var hits: [FileSearchResult] = []
    private var walk: Task<Void, Never>?
    private var interruptedQuery: String?
    private var query = ""
    private var isSearching = false
    private var failure: String?
    private var skippedLinks = 0
    private var currentDirectory = ""
    private var lastProgressDraw = Date.distantPast
    private var lastHitsDraw = Date.distantPast
    private var hasFooterLayout = false
    private var hasActivatedSearch = false
    private var hasOfferedKeyboard = false
    private var isSuppressingDismissPop = false
    private var shouldPopOnDismiss = false

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, FileSearchResult>!
    private let spinner = UIActivityIndicatorView(style: .medium).then { $0.isAccessibilityElement = false }
    private var magnifier: UIView?

    init(root: String, query: String? = nil, scope: Scope = .subfolders) {
        self.root = root
        initialQuery = query
        self.scope = scope
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Search")
        trailingNavigationItems = [Self.actionsItem(menu: nil)]
        updateScopeMenu()
        decorationSource = LocalPathDecoration(
            directory: root,
            screen: PathBarView.Crumb(title: title ?? "", icon: UIImage(systemName: "magnifyingglass")),
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    deinit { walk?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        definesPresentationContext = true

        let search = UISearchController(searchResultsController: nil).then {
            $0.delegate = self
            $0.searchBar.delegate = self
            $0.searchBar.placeholder = String(localized: "Search file names")
            $0.searchBar.searchTextField.do {
                $0.autocapitalizationType = .none
                $0.autocorrectionType = .no
                $0.spellCheckingType = .no
                $0.smartQuotesType = .no
                $0.smartDashesType = .no
                $0.smartInsertDeleteType = .no
            }
            $0.obscuresBackgroundDuringPresentation = false
            $0.hidesNavigationBarDuringPresentation = false
        }
        installSearch(search)
        magnifier = search.searchBar.searchTextField.leftView

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout()).then {
            $0.delegate = self
            $0.alwaysBounceVertical = true
            $0.keyboardDismissMode = .onDrag
        }
        view.addSubview(collectionView)
        collectionView.snp.makeConstraints {
            $0.top.bottom.equalToSuperview()
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
        if #available(iOS 26.0, *) {
            collectionView.topEdgeEffect.style = .soft
            collectionView.bottomEdgeEffect.style = .soft
        }

        let cell = UICollectionView.CellRegistration<IconRowCell, FileSearchResult> { [weak self] cell, _, hit in
            cell.configure(
                name: hit.node.name,
                detail: self?.scope == .folder ? nil : FilePresentation.visibleName(hit.directory),
                image: FilePresentation.image(for: hit.node),
                highlight: self?.query,
                showsDisclosure: hit.node.isNavigable,
                density: AppPreferences.shared.usesCompactLayout ? .compact : .regular
            )
            cell.showThumbnail(for: hit.path, node: hit.node, session: .shared)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collection, indexPath, hit in
            collection.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: hit)
        }
        let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter,
        ) { [weak self] cell, _, _ in
            var content = UIListContentConfiguration.plainFooter()
            content.text = self?.footerText
            cell.contentConfiguration = content
        }
        dataSource.supplementaryViewProvider = { collection, _, indexPath in
            collection.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(preferencesChanged),
            name: .filaPreferencesChanged,
            object: nil
        )
        search.searchBar.text = initialQuery
        start(initialQuery ?? "")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let query = interruptedQuery {
            start(query)
        } else if walk != nil, scope == .subfolders {
            interruptOtherWalks()
        }
        guard !hasActivatedSearch else { return }
        hasActivatedSearch = true
        if (initialQuery ?? "").isEmpty {
            navigationItem.searchController?.isActive = true
            navigationItem.searchController?.searchBar.becomeFirstResponder()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent || navigationController?.topViewController !== self
            || isBeingDismissed || navigationController?.isBeingDismissed == true
        {
            isSuppressingDismissPop = true
            navigationItem.searchController?.isActive = false
            isSuppressingDismissPop = false
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if navigationController?.viewControllers.contains(where: { $0 === self }) != true {
            stopSearch()
        }
    }

    private func updateScopeMenu() {
        let options: [(Scope, String, String)] = [
            (.folder, String(localized: "This Folder"), "folder"),
            (.subfolders, String(localized: "Subfolders"), "square.stack.3d.up"),
        ]
        let actions = options.map { option, title, symbol in
            UIAction(title: title, image: UIImage(systemName: symbol), state: scope == option ? .on : .off) { [weak self] _ in
                self?.selectScope(option)
            }
        }
        navigationItem.rightBarButtonItem?.menu = UIMenu(children: [
            FilaMenu.selection(title: String(localized: "Search In"), actions: actions),
            settingsMenuElement,
        ])
    }

    private func selectScope(_ scope: Scope) {
        guard self.scope != scope else { return }
        self.scope = scope
        updateScopeMenu()
        start(scope == .folder ? navigationItem.searchController?.searchBar.text ?? "" : "")
    }

    private func start(_ needle: String) {
        walk?.cancel()
        walk = nil
        let searchID = UUID()
        self.searchID = searchID
        interruptedQuery = nil
        loadingFolderEntries = []
        hits = []
        query = needle
        failure = nil
        skippedLinks = 0
        currentDirectory = root
        isSearching = scope == .folder ? folderEntries == nil : !needle.isEmpty
        if scope == .folder, let folderEntries {
            filterFolder(folderEntries)
            return
        }
        apply()
        guard isSearching else { return }
        if scope == .subfolders { interruptOtherWalks() }
        walk = Task { [weak self, scope] in
            guard let self, !Task.isCancelled, self.searchID == searchID else { return }
            if scope == .folder {
                do {
                    for try await page in DirectoryReader.pages(in: root, session: session) {
                        guard !Task.isCancelled, self.searchID == searchID else { return }
                        guard page.count <= DirectoryReader.maximumEntryCount - loadingFolderEntries.count else {
                            throw FilaFailure(errno: E2BIG, path: root)
                        }
                        loadingFolderEntries.append(contentsOf: page)
                        filterFolder(loadingFolderEntries)
                    }
                    guard !Task.isCancelled, self.searchID == searchID else { return }
                    folderEntries = loadingFolderEntries
                    loadingFolderEntries = []
                } catch let failure as FilaFailure {
                    guard !Task.isCancelled, self.searchID == searchID else { return }
                    self.failure = FailureText.summary(for: failure)
                } catch {}
            } else {
                let skipped = await FileSearch.run(root: root, needle: needle, session: session) { directory in
                    guard !Task.isCancelled, self.searchID == searchID else { return }
                    self.currentDirectory = directory
                    guard Date().timeIntervalSince(self.lastProgressDraw) > 0.2 else { return }
                    self.lastProgressDraw = Date()
                    self.updateStatus()
                } onHit: { hit in
                    guard !Task.isCancelled, self.searchID == searchID else { return }
                    self.hits.append(hit)
                    guard self.hits.count == 1 || Date().timeIntervalSince(self.lastHitsDraw) > 0.25 else { return }
                    self.lastHitsDraw = Date()
                    self.apply()
                }
                guard !Task.isCancelled, self.searchID == searchID else { return }
                skippedLinks = skipped
            }
            guard !Task.isCancelled, self.searchID == searchID else { return }
            walk = nil
            isSearching = false
            apply()
        }
    }

    private func filterFolder(_ entries: [FileNode]) {
        let arrangement = FileArrangement(
            showsHidden: session.showsHidden,
            sortKey: session.sortKey,
            ascending: session.sortAscending,
            foldersFirst: session.foldersFirst,
        )
        let matches = query.isEmpty ? [] : entries.filter { $0.name.localizedStandardContains(query) }
        hits = arrangement.arrange(matches).map { FileSearchResult(directory: root, node: $0) }
        apply()
    }

    @objc private func preferencesChanged() {
        guard isViewLoaded else { return }
        let compact = AppPreferences.shared.usesCompactLayout
        guard renderedCompactLayout != compact else { return }
        renderedCompactLayout = compact
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: false, completion: nil)
        collectionView.setCollectionViewLayout(makeLayout(), animated: false)
    }

    private func apply() {
        var snapshot = NSDiffableDataSourceSnapshot<Int, FileSearchResult>()
        snapshot.appendSections([0])
        snapshot.appendItems(hits)
        let compact = AppPreferences.shared.usesCompactLayout
        if renderedQuery != query || renderedScope != scope || renderedCompactLayout != compact {
            let existing = Set(dataSource.snapshot().itemIdentifiers)
            snapshot.reconfigureItems(hits.filter(existing.contains))
        }
        renderedQuery = query
        renderedScope = scope
        renderedCompactLayout = compact
        dataSource.apply(snapshot, animatingDifferences: false)
        let showsFooter = footerText != nil
        if showsFooter != hasFooterLayout {
            hasFooterLayout = showsFooter
            collectionView.setCollectionViewLayout(makeLayout(), animated: false)
        } else if showsFooter {
            collectionView.collectionViewLayout.invalidateLayout()
        }
        updateStatus()
    }

    private var footerText: String? {
        guard scope == .subfolders, !hits.isEmpty else { return nil }
        var lines: [String] = []
        if hits.count >= FileSearch.resultLimit {
            lines.append(String(localized: "Showing the first \(FileSearch.resultLimit) matches. Try a more specific name."))
        }
        if skippedLinks > 0 {
            lines.append(String(localized: "Symbolic links were not followed, so items they point to were not searched."))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func makeLayout() -> UICollectionViewLayout {
        var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
        configuration.backgroundColor = .clear
        let footer = hasFooterLayout
        return UICollectionViewCompositionalLayout { _, environment in
            let section = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            if footer { section.boundarySupplementaryItems = [FileBrowserViewController.footerItem()] }
            return section
        }
    }

    private func updateStatus() {
        collectionView.showStatus(status, followsKeyboard: true)
        let field = navigationItem.searchController?.searchBar.searchTextField
        if isSearching, !hits.isEmpty {
            spinner.startAnimating()
            field?.leftView = spinner
        } else {
            spinner.stopAnimating()
            field?.leftView = magnifier
        }
    }

    private func stopSearch() {
        walk?.cancel()
        walk = nil
        searchID = UUID()
        loadingFolderEntries = []
        isSearching = false
        updateStatus()
    }

    private func popAfterClosingSearch() {
        stopSearch()
        guard let navigation = navigationController,
              navigation.topViewController === self,
              navigation.viewControllers.count > 1,
              !isMovingFromParent,
              !isBeingDismissed else { return }
        navigation.popViewController(animated: true)
    }

    private func interruptOtherWalks() {
        for case let other as SearchViewController in navigationController?.viewControllers ?? []
            where other !== self && other.walk != nil && other.scope == .subfolders
        {
            other.stopSearch()
            other.interruptedQuery = other.query
        }
    }

    private var status: StatusView.Content? {
        guard hits.isEmpty else { return nil }
        if let failure {
            return .message(symbol: "exclamationmark.triangle", title: String(localized: "Unable to Read Folder"), detail: failure)
        }
        if isSearching {
            return .loading(String(localized: "Searching…"), detail: currentDirectory)
        }
        guard !query.isEmpty else {
            return .message(
                symbol: "magnifyingglass",
                title: scope == .folder ? String(localized: "Search This Folder") : String(localized: "Search Subfolders"),
                detail: scope == .subfolders ? String(localized: "Enter a name, then tap Search to include subfolders.") : nil,
            )
        }
        let detail = scope == .folder
            ? String(localized: "Nothing in this folder matches “\(query)”.")
            : String(localized: "Nothing in this folder or its subfolders matches “\(query)”.")
        return .message(symbol: "magnifyingglass", title: String(localized: "No Matches"), detail: detail)
    }
}

extension SearchViewController: UISearchControllerDelegate {
    /// Defer focus one turn: becomeFirstResponder() is ignored mid-presentation.
    func didPresentSearchController(_ searchController: UISearchController) {
        guard !hasOfferedKeyboard else { return }
        hasOfferedKeyboard = true
        DispatchQueue.main.async { searchController.searchBar.becomeFirstResponder() }
    }

    func willDismissSearchController(_: UISearchController) {
        shouldPopOnDismiss = !isSuppressingDismissPop
    }

    func didDismissSearchController(_: UISearchController) {
        guard shouldPopOnDismiss else { return }
        shouldPopOnDismiss = false
        popAfterClosingSearch()
    }
}

extension SearchViewController: UISearchBarDelegate {
    func searchBar(_: UISearchBar, textDidChange searchText: String) {
        guard scope == .folder else { start(""); return }
        query = searchText
        if let folderEntries { filterFolder(folderEntries) }
        else if isSearching { filterFolder(loadingFolderEntries) }
        else { start(searchText) }
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
        start(searchBar.text ?? "")
    }

    func searchBarCancelButtonClicked(_: UISearchBar) {
        stopSearch()
        if navigationItem.searchController?.isActive != true {
            popAfterClosingSearch()
        }
    }
}

extension SearchViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let hit = dataSource.itemIdentifier(for: indexPath) else { return }
        open(hit)
    }

    private func open(_ hit: FileSearchResult) {
        if hit.node.isNavigable {
            navigationController?.pushViewController(FileBrowserViewController(directory: hit.path), animated: true)
        } else {
            Task { await openFile(at: hit.path, session: session) }
        }
    }

    func collectionView(_: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let hit = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            var additional: [UIMenuElement] = [
                UIAction(title: String(localized: "Reveal in Folder"), image: UIImage(systemName: "folder")) { [weak self] _ in
                    self?.shell?.follow(.reveal(hit.path))
                },
            ]
            if hit.node.isNavigable {
                additional.append(UIAction(title: String(localized: "Open in New Tab"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                    self?.shell?.openInNewTab(hit.path)
                })
            }
            let actions = FileActions(presenter: self, directory: hit.directory) { [weak self] in
                guard let self else { return }
                hits.removeAll { $0 == hit }
                folderEntries?.removeAll { $0 == hit.node }
                apply()
            }
            return UIMenu(
                title: hit.node.name,
                children: actions.menuElements(for: hit.path, node: hit.node, additional: additional) { [weak self] in self?.open(hit) },
            )
        }
    }
}
