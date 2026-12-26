import FilaBackendKit
import FilaBackendUI
import FilaClient
import FilaLog
import FilaProtocol
import SnapKit
import Then
import UIKit

final class FileBrowserViewController: BackendListViewController<FileNode>, TabContentDecorationSource {
    let directory: String
    let session = FileSession.shared

    var isTrash: Bool { FileActions.isTrash(directory) }
    var appFolders: [String: FolderDecoration] = [:]
    var removingNames: Set<String> = []
    var removedNames: [String: Int] = [:]
    var listingGeneration = 0
    var rearrangesWhenMenuCloses = false
    var titleLongPress: UILongPressGestureRecognizer?
    var restoredScrollOffset: Double?

    private var volume: VolumeInfo?
    private var volumeTask: Task<Void, Never>?
    private weak var footerView: BrowserFooterView?
    private var footerFacts: [BrowserFooterView.Fact] = []
    private var pendingSelection: String?
    private var revealedNames: Set<String> = []
    private var decoratedWithApplications = SystemCapabilities.showsApplications
    private var crumbArtwork: [String: UIImage] = [:]
    private var borrowedLeftItems: [UIBarButtonItem]?
    private var displayedTaskCount: Int?
    private var listCell: UICollectionView.CellRegistration<IconRowCell, FileNode>!
    private var gridCell: UICollectionView.CellRegistration<BrowserGridCell, FileNode>!

    private lazy var clipboardItem = makeClipboardItem { [weak self] in self?.paste(mode: $0) }
    private lazy var pasteLink = PasteLinkItem(
        availabilityChanged: { [weak self] in self?.clipboardChanged() },
        receive: { [weak self] in self?.download(pasted: $0) },
    )
    private lazy var favoritesMenu = makeCurrentCrumbMenu()
    private lazy var placesMenu = makeCurrentCrumbPlacesMenu()
    private lazy var moreButton = UIBarButtonItem.icon(systemName: "ellipsis", title: String(localized: "More"), menu: makeMoreMenu())

    override var maximumItemCount: Int { DirectoryReader.maximumEntryCount }
    override var traceName: String { directory }
    override var currentCrumbMenu: UIMenu? { favoritesMenu }
    override var currentCrumbLongPressMenu: UIMenu? { placesMenu }

    private var folderTitle: String {
        if directory == "/" { return String(localized: "Root") }
        if isTrash { return String(localized: "Trash") }
        return FilePresentation.visibleName((directory as NSString).lastPathComponent)
    }

    var scrollOffset: Double {
        if let restoredScrollOffset { return restoredScrollOffset }
        return isViewLoaded ? Double(collectionView.contentOffset.y) : 0
    }

    init(directory: String, select: String? = nil) {
        self.directory = directory
        pendingSelection = select
        super.init()
        navigationItem.title = folderTitle
        trailingNavigationItems = barItems
        wantsSearchButton = true
        buildRegistrations()
        NotificationCenter.default.addObserver(self, selector: #selector(clipboardChanged), name: .filaClipboardChanged, object: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    deinit { volumeTask?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = folderTitle
        buildHierarchy()
        let footer = UICollectionView.SupplementaryRegistration<BrowserFooterView>(
            elementKind: UICollectionView.elementKindSectionFooter,
        ) { [weak self] view, _, _ in
            guard let self else { return }
            footerView = view
            view.facts = footerFacts
        }
        dataSource.supplementaryViewProvider = { collection, _, indexPath in
            collection.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
        }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(preferencesChanged(_:)), name: .filaPreferencesChanged, object: nil)
        nc.addObserver(self, selector: #selector(refreshTaskIcon), name: .filaOperationsChanged, object: nil)
        nc.addObserver(self, selector: #selector(sceneDidEnterBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        pasteLink.refresh()
        updateChrome()
        _ = session.operations
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        restoreScrollOffsetIfArrived()
        session.setLastDirectory(directory)
        installTitleLongPress()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        volumeTask?.cancel()
        volumeTask = nil
    }

    override func changes() async throws -> AsyncThrowingStream<Void, Error>? {
        let service = try await session.local.fileService()
        guard let location = session.local.servicePath(forAbsolute: directory) else { return nil }
        return try await service.changes(in: location)
    }

    func recordDirectoryUse() {
        guard viewIfLoaded?.window != nil, navigationController?.topViewController === self,
              loadFailure == nil, !isLoading || !items.isEmpty else { return }
        session.noteVisit(directory: directory)
    }

    @objc private func sceneDidEnterBackground(_ note: Notification) {
        if let scene = note.object as? UIScene, scene === viewIfLoaded?.window?.windowScene { recordDirectoryUse() }
    }

    override func setEditing(_ editing: Bool, animated: Bool) {
        let modeChanged = editing != isEditing
        if editing, modeChanged {
            recordDirectoryUse()
            collectionView.indexPathsForSelectedItems?.forEach { collectionView.deselectItem(at: $0, animated: false) }
        }
        super.setEditing(editing, animated: animated)
        collectionView.isEditing = editing
        view.setNeedsLayout()
        if editing, borrowedLeftItems == nil {
            borrowedLeftItems = navigationItem.leftBarButtonItems ?? []
        }
        if !editing {
            collectionView.indexPathsForSelectedItems?.forEach { collectionView.deselectItem(at: $0, animated: false) }
        }
        updateChrome(animated: animated && modeChanged)
    }

    func viewPreferenceChanged(relayout: Bool) {
        recordDirectoryUse()
        if relayout { applyLayoutPreference() } else { applySnapshot(animated: true) }
        NotificationCenter.default.post(name: .filaPreferencesChanged, object: self)
    }

    @objc private func preferencesChanged(_ note: Notification) {
        guard note.object as AnyObject? !== self else { return }
        applyLayoutPreference()
        if decoratedWithApplications != SystemCapabilities.showsApplications {
            decoratedWithApplications = SystemCapabilities.showsApplications
            reload()
        }
    }

    // MARK: - Decoration

    func decorationCrumbs(for _: TabContentViewController) -> [PathBarView.Crumb] {
        PathBarView.localCrumbs(for: directory).map { crumb in
            crumbArtwork[crumb.target].map { PathBarView.Crumb(title: crumb.title, target: crumb.target, icon: $0) } ?? crumb
        }
    }

    func tabContent(_: TabContentViewController, didSelectDecorationCrumb crumb: PathBarView.Crumb) {
        open(directory: crumb.target)
    }

    // MARK: - Hierarchy & Layout

    private func buildHierarchy() {
        Task { [weak self, directory] in
            guard let applications = SystemCapabilities.applications,
                  let artwork = SystemCapabilities.applicationArtwork else { return }
            let decoration = await applications.decorationLookup()
            var found: [String: UIImage] = [:]
            for crumb in PathBarView.localCrumbs(for: directory) {
                guard let id = decoration(crumb.target)?.applicationIdentifier,
                      let icon = await artwork.icon(for: id) else { continue }
                found[crumb.target] = icon
            }
            guard let self, !found.isEmpty else { return }
            crumbArtwork = found
            reloadDecoration()
        }
        collectionView.do {
            $0.delegate = self
            $0.dragDelegate = self
            $0.dropDelegate = self
            $0.dragInteractionEnabled = true
            $0.allowsMultipleSelectionDuringEditing = true
        }
    }

    private var barItems: [UIBarButtonItem] {
        guard !isEditing, !isTrash else { return [moreItem()] }
        return [moreItem()] + (FileClipboard.shared.isEmpty ? [] : [clipboardItem]) + (pasteLink.isAvailable ? [pasteLink.barItem] : [])
    }

    override func search() { presentSearch() }

    static func footerItem() -> NSCollectionLayoutBoundarySupplementaryItem {
        NSCollectionLayoutBoundarySupplementaryItem(
            layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44)),
            elementKind: UICollectionView.elementKindSectionFooter,
            alignment: .bottom,
        )
    }

    override func makeLayout() -> UICollectionViewLayout {
        switch session.layout(for: directory) {
        case .list:
            let configuration = UICollectionLayoutListConfiguration(appearance: .plain).with {
                $0.backgroundColor = .clear
                $0.itemSeparatorHandler = { indexPath, section in
                    guard indexPath.item == 0 else { return section }
                    var config = section
                    config.topSeparatorVisibility = .hidden
                    return config
                }
                $0.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                    guard let self, let node = dataSource.itemIdentifier(for: indexPath) else { return nil }
                    let title = isTrash ? String(localized: "Delete Permanently") : FileActions.deleteTitle
                    let delete = UIContextualAction(style: .destructive, title: title) { _, _, done in
                        self.delete([self.path(of: node)])
                        done(true)
                    }
                    delete.image = UIImage(systemName: "trash")
                    return UISwipeActionsConfiguration(actions: [delete])
                }
            }
            return UICollectionViewCompositionalLayout { _, environment in
                let section = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
                section.boundarySupplementaryItems = [Self.footerItem()]
                return section
            }
        case .grid:
            return UICollectionViewCompositionalLayout { _, environment in
                let columns = max(2, Int(environment.container.effectiveContentSize.width / 112))
                let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .fractionalHeight(1)))
                let height = 84 + UIFont.preferredFont(forTextStyle: .footnote).lineHeight * 2
                let group = NSCollectionLayoutGroup.horizontal(
                    layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height)),
                    subitem: item,
                    count: columns,
                )
                group.interItemSpacing = .fixed(FilaUI.Spacing.small)
                let side = FilaUI.horizontalListMargin(
                    for: environment.traitCollection,
                    containerWidth: environment.container.effectiveContentSize.width,
                )
                return NSCollectionLayoutSection(group: group).then {
                    $0.interGroupSpacing = FilaUI.Spacing.small
                    $0.contentInsets = .init(
                        top: FilaUI.Spacing.small, leading: side,
                        bottom: FilaUI.Spacing.small, trailing: side,
                    )
                    $0.boundarySupplementaryItems = [Self.footerItem()]
                }
            }
        }
    }

    private func buildRegistrations() {
        listCell = UICollectionView.CellRegistration<IconRowCell, FileNode> { [weak self] cell, _, node in
            guard let self else { return }
            let density: IconRowCell.Density = AppPreferences.shared.usesCompactLayout ? .compact : .regular
            cell.configure(node, decoration: appFolders[node.name], density: density)
            cell.showThumbnail(for: path(of: node), node: node, session: session)
            if !isTrash {
                cell.showProperties { [weak self] in
                    guard let self else { return }
                    FileActions(presenter: self, directory: directory).showProperties(path(of: node))
                }
            }
        }
        gridCell = UICollectionView.CellRegistration<BrowserGridCell, FileNode> { [weak self] cell, _, node in
            guard let self else { return }
            cell.configure(node: node, path: path(of: node), session: session, decoration: appFolders[node.name])
        }
    }

    override func makeCell(_ collectionView: UICollectionView, at indexPath: IndexPath, for item: FileNode) -> UICollectionViewCell {
        switch session.layout(for: directory) {
        case .list: collectionView.dequeueConfiguredReusableCell(using: listCell, for: indexPath, item: item)
        case .grid: collectionView.dequeueConfiguredReusableCell(using: gridCell, for: indexPath, item: item)
        }
    }

    func applyLayoutPreference() {
        collectionView.setCollectionViewLayout(makeLayout(), animated: false)
        redraw()
        updateChrome()
    }

    override var statusContent: StatusView.Content? {
        guard visible.isEmpty else { return nil }
        if let loadFailure {
            let listingFailure = loadFailure as? FilaFailure
            if isTrash, let listingFailure, listingFailure.code == .notFound || listingFailure.systemError == ENOENT {
                return .message(
                    symbol: "trash",
                    artwork: "trash-empty-large",
                    title: String(localized: "No Trash Yet"),
                    detail: String(localized: "Deleted items are moved here so they can be put back."),
                    button: String(localized: "Create Trash"),
                )
            }
            return .message(
                symbol: "exclamationmark.triangle",
                title: String(localized: "Unable to Read Folder"),
                detail: listingFailure.map(FailureText.summary) ?? loadFailure.localizedDescription,
            )
        }
        if isLoading { return .loading(String(localized: "Reading Folder…")) }
        if !items.isEmpty {
            return .message(
                symbol: "eye.slash",
                title: String(localized: "Only Hidden Items"),
                detail: String(localized: "Turn on Show Hidden Files to see them."),
            )
        }
        if isTrash {
            return .message(
                symbol: "trash",
                artwork: "trash-empty-large",
                title: String(localized: "Trash Is Empty"),
                detail: String(localized: "Deleted items are moved here so they can be put back."),
            )
        }
        return .message(symbol: "folder", title: String(localized: "Folder Is Empty"))
    }

    override func statusAction() {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await session.perform { link in
                    try await link.create(.directory, at: self.directory)
                    try await link.setAttributes(AttributeChange(mode: 0o700), at: self.directory)
                }
                reload()
            } catch let failure as FilaFailure {
                self.report(failure)
            } catch {}
        }
    }

    // MARK: - Loading & Snapshot

    override func load() -> AsyncThrowingStream<[FileNode], Error> {
        listingGeneration += 1
        return DirectoryReader.stream(in: directory, session: session)
    }

    override func willStartInitialLoad() { appFolders = [:] }

    override func loadDidFail(_ error: Error, hadRows: Bool) {
        let failure = error as? FilaFailure
        FilaLog.log(
            failure.map { FilaLog.level(for: $0.code) } ?? .error,
            "listing \(directory) \(failure.map(FilaLog.describe) ?? String(describing: error))",
        )
        if hadRows, let failure { report(failure) }
    }

    override func loadDidComplete(received: Int, elapsed: TimeInterval, failed: Bool) async {
        if !failed {
            listingDidComplete(generation: listingGeneration)
            FilaLog.verbose(
                "listed \(directory): \(received) entr(ies)"
                    + (isTruncated ? " (truncated)" : "")
                    + " in \(Int(elapsed * 1000))ms",
            )
        }
        decoratedWithApplications = SystemCapabilities.showsApplications
        volumeTask?.cancel()
        volumeTask = Task { [weak self] in
            guard let self else { return }
            let volume = try? await session.perform(retryOnDisconnect: true) { try await $0.volumeInfo(for: self.directory) }
            guard !Task.isCancelled else { return }
            self.volume = volume
            updateFooter()
        }
        let appFolders = await SystemCapabilities.applications?.decorations(
            in: directory,
            entries: items.map { (name: $0.name, isDirectory: $0.kind == .directory) },
        ) ?? [:]
        guard !Task.isCancelled else { return }
        let refresh = !self.appFolders.isEmpty || !appFolders.isEmpty
        self.appFolders = appFolders
        if refresh { reconfigureVisibleItems() }
    }

    func reveal(_ name: String) {
        guard !isEditing else { return }
        pendingSelection = name
        if isViewLoaded { revealPendingSelectionIfArrived() }
        reload()
    }

    private func revealPendingSelectionIfArrived() {
        guard let name = pendingSelection else { return }
        guard let index = visible.firstIndex(where: { $0.name == name }) else {
            if !session.showsHidden, !revealedNames.contains(name), items.contains(where: { $0.name == name }) {
                revealedNames.insert(name)
                applySnapshot(animated: false)
            }
            return
        }
        pendingSelection = nil
        collectionView.selectItem(at: IndexPath(item: index, section: 0), animated: viewIfLoaded?.window != nil, scrollPosition: .centeredVertically)
    }

    private func restoreScrollOffsetIfArrived() {
        guard viewIfLoaded?.window != nil, collectionView.bounds.height > 0,
              let offset = restoredScrollOffset, !visible.isEmpty else { return }
        guard offset > 0 else { restoredScrollOffset = nil; return }
        collectionView.layoutIfNeeded()
        let insets = collectionView.adjustedContentInset
        let reachable = collectionView.contentSize.height + insets.top + insets.bottom - collectionView.bounds.height
        guard reachable > 0 else { return }
        restoredScrollOffset = nil
        collectionView.setContentOffset(CGPoint(x: 0, y: min(CGFloat(offset), reachable - insets.top)), animated: false)
    }

    override func snapshotDidApply() {
        revealPendingSelectionIfArrived()
        restoreScrollOffsetIfArrived()
        updateFooter()
        if isEditing { updateChrome() }
    }

    override func arrange(_ nodes: [FileNode]) -> [FileNode] { arrangement.arrange(nodes) }

    override func arranger() -> (@Sendable ([FileNode]) -> [FileNode])? {
        let arrangement = arrangement
        return { arrangement.arrange($0) }
    }

    private var arrangement: FileArrangement {
        FileArrangement(
            showsHidden: session.showsHidden,
            sortKey: session.sortKey,
            ascending: session.sortAscending,
            foldersFirst: session.foldersFirst,
            excluded: removingNames.union(removedNames.keys),
            revealed: revealedNames,
        )
    }

    /// The system volume, where a package-installed Fila opens, is read-only; a download goes to Inbox instead.
    var downloadDirectory: String {
        guard volume?.isReadOnly == true else { return directory }
        return session.local.environment.inboxDirectory ?? directory
    }

    // MARK: - Footer

    private func updateFooter() {
        guard !visible.isEmpty else { return setFooter([]) }
        var facts = [BrowserFooterView.Fact(text: String(localized: "\(visible.count) items")) { [weak self] in
            guard let self else { return }
            FileActions(presenter: self, directory: directory).showProperties(directory)
        }]
        if isTruncated {
            facts.append(BrowserFooterView.Fact(text: String(localized: "Not all items shown")) {})
        }
        if let volume {
            let showVolume: () -> Void = { [weak self] in
                guard let self else { return }
                let openMount: ((String) -> Void)? = session.hello?.backend == .local(reach: .container)
                    ? nil
                    : { [weak self] in self?.open(directory: $0) }
                presentAsSheet(UINavigationController(
                    rootViewController: FileSystemPropertiesViewController(volume: volume, openMountPoint: openMount),
                ))
            }
            facts.append(BrowserFooterView.Fact(text: FilePresentation.byteLabel(volume.availableByteCount), action: showVolume))
            if volume.isReadOnly {
                facts.append(BrowserFooterView.Fact(text: String(localized: "Read Only"), action: showVolume))
            }
        }
        setFooter(facts)
    }

    private func setFooter(_ facts: [BrowserFooterView.Fact]) {
        guard footerFacts.map(\.text) != facts.map(\.text) else { return }
        footerFacts = facts
        footerView?.facts = facts
        guard footerView != nil else { return }
        let context = UICollectionViewLayoutInvalidationContext()
        context.invalidateSupplementaryElements(ofKind: UICollectionView.elementKindSectionFooter, at: [IndexPath(item: 0, section: 0)])
        collectionView.collectionViewLayout.invalidateLayout(with: context)
    }

    // MARK: - Chrome & Selection

    private var selectedCount: Int { collectionView.indexPathsForSelectedItems?.count ?? 0 }

    func updateChrome(animated: Bool = false) {
        guard isViewLoaded, navigationController?.topViewController === self else { return }
        navigationController?.setNavigationBarHidden(false, animated: false)
        navigationItem.setHidesBackButton(isEditing, animated: animated)

        guard isEditing else {
            navigationItem.title = folderTitle
            if let borrowed = borrowedLeftItems {
                navigationItem.leftBarButtonItems = borrowed.isEmpty ? nil : borrowed
                borrowedLeftItems = nil
                shell?.configureSidebarButton(for: self)
            }
            trailingNavigationItems = barItems
            setToolbarOverride(nil, animated: animated)
            updateFooter()
            return
        }

        let count = selectedCount
        navigationItem.title = count == 0 ? String(localized: "Select Items") : String(localized: "\(count) Selected")
        navigationItem.leftBarButtonItems = [
            UIBarButtonItem.icon(systemName: "xmark", title: String(localized: "Cancel")) { [weak self] in
                self?.setEditing(false, animated: true)
            },
        ]
        trailingNavigationItems = []

        let items = selectionToolbar
        let allSelected = count == visible.count && !visible.isEmpty
        items.selectAll.image = UIImage(systemName: allSelected ? "checkmark.circle.fill" : "checkmark.circle")
        items.selectAll.accessibilityLabel = allSelected ? String(localized: "Deselect All") : String(localized: "Select All")
        items.selectAll.title = items.selectAll.accessibilityLabel
        items.selectAll.isEnabled = !visible.isEmpty
        let deleteLabel = isTrash ? String(localized: "Delete Permanently") : FileActions.deleteTitle
        items.delete.image = UIImage(systemName: "trash")
        items.delete.accessibilityLabel = deleteLabel
        items.delete.title = deleteLabel
        for item in [items.copy, items.move, items.compress, items.putBack, items.delete] { item.isEnabled = count > 0 }

        guard toolbarOverride?.first !== items.selectAll else { return }
        if isTrash {
            setToolbarOverride([items.selectAll, .flexibleSpace(), items.putBack, .flexibleSpace(), items.delete], animated: false)
        } else if #available(iOS 26.0, *) {
            setToolbarOverride([items.selectAll, .flexibleSpace(), items.copy, items.move, items.compress, .flexibleSpace(), items.delete], animated: animated)
        } else {
            setToolbarOverride([
                items.selectAll, .flexibleSpace(), items.copy, .flexibleSpace(), items.move,
                .flexibleSpace(), items.compress, .flexibleSpace(), items.delete,
            ], animated: false)
        }
    }

    private lazy var selectionToolbar: (
        selectAll: UIBarButtonItem, copy: UIBarButtonItem, move: UIBarButtonItem,
        compress: UIBarButtonItem, putBack: UIBarButtonItem, delete: UIBarButtonItem,
    ) = {
        let selectAll = UIBarButtonItem.icon(systemName: "checkmark.circle") { [weak self] in
            guard let self else { return }
            setAllSelected(selectedCount != visible.count)
        }
        let copy = UIBarButtonItem.icon(systemName: "doc.on.doc", title: String(localized: "Copy")) { [weak self] in
            self?.takeSelection(cut: false)
        }
        let move = UIBarButtonItem.icon(systemName: "scissors", title: String(localized: "Move")) { [weak self] in
            self?.takeSelection(cut: true)
        }
        let compress = UIBarButtonItem.icon(systemName: "doc.zipper", title: String(localized: "Compress")) { [weak self] in
            guard let self else { return }
            FileActions(presenter: self, directory: directory).promptCompress(selectedPaths())
        }
        let putBack = UIBarButtonItem.icon(systemName: "arrow.uturn.backward", title: String(localized: "Put Back")) { [weak self] in
            guard let self else { return }
            self.putBack(selectedPaths())
        }
        let delete = UIBarButtonItem.icon(systemName: "trash") { [weak self] in
            guard let self else { return }
            self.delete(selectedPaths())
        }.then { $0.tintColor = .systemRed }
        if #available(iOS 26.0, *) {
            for item in [selectAll, putBack, delete] { item.sharesBackground = false }
            for (item, id) in [(selectAll, "selectAll"), (copy, "copy"), (move, "move"), (compress, "compress"), (putBack, "putBack"), (delete, "delete")] {
                item.identifier = id
            }
        }
        return (selectAll, copy, move, compress, putBack, delete)
    }()

    func makeMoreMenu() -> UIMenu {
        UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] done in
                guard let self else { done([]); return }
                recordDirectoryUse()
                let select = UIAction(
                    title: String(localized: "Select"),
                    image: UIImage(systemName: "checkmark.circle"),
                    attributes: visible.isEmpty ? .disabled : [],
                ) { [weak self] _ in self?.setEditing(true, animated: true) }
                let running = session.operations.operations.filter(\.isRunning).count
                done(browserMenuElements(selectAction: select, runningTasks: running))
            },
        ])
    }

    func refreshMoreMenu() { moreButton.menu = makeMoreMenu() }
    @objc private func refreshTaskIcon() { _ = moreItem() }

    private func moreItem() -> UIBarButtonItem {
        let running = session.operations.operations.filter(\.isRunning).count
        guard displayedTaskCount != running else { return moreButton }
        if displayedTaskCount.map({ min($0, 50) }) != min(running, 50) {
            moreButton.image = UIImage(systemName: running > 0 ? "\(min(running, 50)).circle" : "ellipsis")
        }
        displayedTaskCount = running
        moreButton.accessibilityValue = running > 0 ? String(localized: "\(running) in progress") : nil
        return moreButton
    }

    @objc private func clipboardChanged() {
        if !isEditing { trailingNavigationItems = barItems }
    }

    func select(_ node: FileNode) {
        guard let indexPath = dataSource.indexPath(for: node) else { return }
        setEditing(true, animated: true)
        collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
        updateChrome()
    }

    private func setAllSelected(_ selected: Bool) {
        for row in visible.indices {
            let indexPath = IndexPath(item: row, section: 0)
            if selected { collectionView.selectItem(at: indexPath, animated: false, scrollPosition: []) }
            else { collectionView.deselectItem(at: indexPath, animated: false) }
        }
        updateChrome()
    }

    func selectedPaths() -> [String] {
        (collectionView.indexPathsForSelectedItems ?? []).compactMap { dataSource.itemIdentifier(for: $0) }.map(path(of:))
    }

    // MARK: - Keyboard

    override var keyCommands: [UIKeyCommand]? {
        var commands = [
            UIKeyCommand(title: String(localized: "Refresh"), action: #selector(commandRefresh), input: "r", modifierFlags: .command),
            UIKeyCommand(title: String(localized: "Go to Path…"), action: #selector(commandGoToPath), input: "g", modifierFlags: [.command, .shift]),
            UIKeyCommand(title: String(localized: "Search Here…"), action: #selector(commandSearch), input: "f", modifierFlags: [.command, .shift]),
            UIKeyCommand(title: String(localized: "Show Hidden Files"), action: #selector(commandToggleHidden), input: ".", modifierFlags: .command),
        ]
        if !isTrash {
            commands += [
                UIKeyCommand(title: String(localized: "New Folder"), action: #selector(commandNewFolder), input: "n", modifierFlags: [.command, .shift]),
                UIKeyCommand(title: String(localized: "Paste"), action: #selector(commandPaste), input: "v", modifierFlags: .command),
            ]
        }
        return commands
    }

    override func refreshRequested() { commandRefresh() }
    @objc private func commandRefresh() { recordDirectoryUse(); reload() }
    @objc private func commandNewFolder() { promptCreate(.directory) }
    @objc private func commandGoToPath() { promptGoToPath() }
    @objc private func commandSearch() { presentSearch() }
    @objc private func commandPaste() { paste(mode: FileClipboard.shared.isCut ? .move : .copy) }

    @objc private func commandToggleHidden() {
        recordDirectoryUse()
        session.setShowsHidden(!session.showsHidden)
        applySnapshot(animated: true)
    }
}
