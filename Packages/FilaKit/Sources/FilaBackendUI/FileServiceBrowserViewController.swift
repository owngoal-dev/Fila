#if canImport(UIKit)
    import FilaBackendKit
    import Then
    import UIKit

    public final class FileServiceBrowserViewController: BackendListViewController<FileEntry>, TabContentDecorationSource {
        public static let previewSizeLimit: Int64 = 512 * 1024 * 1024

        public let backend: any FileBackend
        public let path: ServicePath
        private var visitRecorded = false
        private var truncationReported = false
        private var previewTask: Task<Void, Never>?
        private var pendingPreview: PreviewDownload?
        private var favoritesSnapshot: Set<ServicePath> = []
        private var sidebarTask: Task<Void, Never>?

        private let cell = UICollectionView.CellRegistration<BackendRowCell, FileEntry> { cell, _, entry in
            let icon = BackendScreens.shell?.fileIcon(named: entry.name, isDirectory: entry.entersDirectory)
            cell.configure(
                name: entry.name,
                detail: FileServiceBrowserViewController.detail(for: entry),
                image: icon,
                showsDisclosure: entry.entersDirectory,
            )
            cell.contentView.alpha = entry.isHidden ? 0.55 : 1
        }

        private var bundle: Bundle { .module }
        private var isFavorite: Bool { favoritesSnapshot.contains(path) }
        private var barItems: [UIBarButtonItem] { [actionsItem] + (BackendScreens.shell?.clipboard == nil ? [] : [clipboardItem]) }

        private lazy var clipboardItem = makeClipboardItem { [weak self] mode in
            guard let self else { return }
            BackendScreens.shell?.paste(into: FileLocation(backend: backend.id, path: path), mode: mode, from: self)
        }

        private lazy var actionsItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis"),
            menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.actionElements() ?? []) }]),
        ).then {
            $0.accessibilityLabel = String(localized: "Actions", bundle: bundle)
        }

        public init(backend: any FileBackend, path: ServicePath) {
            self.backend = backend
            self.path = path
            super.init()
            title = path.name ?? backend.root.displayName
            trailingNavigationItems = barItems
            NotificationCenter.default.addObserver(self, selector: #selector(clipboardChanged), name: .filaClipboardChanged, object: nil)
        }

        deinit {
            previewTask?.cancel()
            sidebarTask?.cancel()
        }

        @objc private func clipboardChanged() { trailingNavigationItems = barItems }

        // MARK: - Decoration

        public func decorationCrumbs(for _: TabContentViewController) -> [PathBarView.Crumb] {
            let shell = BackendScreens.shell
            var crumbs = [PathBarView.Crumb(title: backend.root.displayName, target: ServicePath.root.description, icon: shell?.rootArtwork(for: backend.root))]
            var prefix = ServicePath.root
            for component in path.components {
                guard let next = try? prefix.appending(component) else { break }
                prefix = next
                crumbs.append(PathBarView.Crumb(title: component, target: prefix.description, icon: shell?.fileIcon(named: component, isDirectory: true)))
            }
            return crumbs
        }

        public func tabContent(_: TabContentViewController, didSelectDecorationCrumb crumb: PathBarView.Crumb) {
            guard let ancestor = try? ServicePath(crumb.target), let navigation = navigationController else { return }
            if let existing = navigation.viewControllers.last(where: { ($0 as? FileServiceBrowserViewController).map { $0.backend.id == backend.id && $0.path == ancestor } == true }) {
                navigation.popToViewController(existing, animated: true)
            } else {
                navigation.pushViewController(FileServiceBrowserViewController(backend: backend, path: ancestor), animated: true)
            }
        }

        private func actionElements() -> [UIMenuElement] {
            let favorite = isFavorite
            let toggle = UIAction(
                title: favorite ? String(localized: "Remove from Favorites", bundle: bundle) : String(localized: "Add to Favorites", bundle: bundle),
                image: UIImage(systemName: favorite ? "star.slash" : "star"),
            ) { [weak self] _ in
                guard let self else { return }
                do {
                    try backend.setFavorite(path, included: !favorite)
                } catch {
                    BackendScreens.shell?.alert(
                        title: String(localized: "Could Not Save Favorite", bundle: bundle),
                        message: BackendScreens.shell?.failureText(for: error) ?? String(describing: error),
                    )
                }
            }
            let refresh = UIAction(title: String(localized: "Refresh", bundle: bundle), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.reload()
            }
            return [
                UIMenu(options: .displayInline, children: [toggle]),
                UIMenu(options: .displayInline, children: [refresh]),
                settingsMenuElement,
            ]
        }

        override public func viewDidLoad() {
            super.viewDidLoad()
            collectionView.delegate = self
            collectionView.dragDelegate = self
            collectionView.dropDelegate = self
            collectionView.dragInteractionEnabled = true
            sidebarTask = Task { [weak self, backend] in
                for await snapshot in backend.sidebarUpdates() {
                    guard !Task.isCancelled, let self else { return }
                    favoritesSnapshot = Set(snapshot.favorites.compactMap(\.path))
                }
            }
        }

        // MARK: - List hooks

        override public func makeCell(_ collectionView: UICollectionView, at indexPath: IndexPath, for item: FileEntry) -> UICollectionViewCell {
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: item)
        }

        override public func load() -> AsyncThrowingStream<[FileEntry], Error> {
            let backend = backend, path = path
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        let service = try await backend.fileService()
                        for try await batch in try await service.list(path) {
                            try Task.checkCancellation()
                            continuation.yield(batch)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        override public func changes() async throws -> AsyncThrowingStream<Void, Error>? {
            try await backend.fileService().changes(in: path)
        }

        override public func arrange(_ items: [FileEntry]) -> [FileEntry] {
            var seen = Set<String>()
            return items.filter { seen.insert($0.name).inserted }.sorted { a, b in
                a.entersDirectory != b.entersDirectory ? a.entersDirectory : a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }

        override public var statusContent: StatusView.Content? {
            guard visible.isEmpty else { return nil }
            if isLoading, items.isEmpty {
                return .loading(String(localized: "Connecting…", bundle: bundle))
            }
            if let loadFailure {
                return .message(
                    symbol: "exclamationmark.triangle",
                    title: String(localized: "Unable to List Folder", bundle: bundle),
                    detail: BackendScreens.shell?.failureText(for: loadFailure) ?? loadFailure.localizedDescription,
                    button: String(localized: "Try Again", bundle: bundle),
                )
            }
            return .message(
                symbol: "folder",
                title: String(localized: "Empty Folder", bundle: bundle),
                detail: String(localized: "This folder is empty. Open another folder, or go back.", bundle: bundle),
            )
        }

        override public func statusAction() { reload() }

        override public func loadDidFail(_ error: Error, hadRows: Bool) {
            guard hadRows else { return }
            BackendScreens.shell?.alert(
                title: String(localized: "Could Not Refresh", bundle: bundle),
                message: BackendScreens.shell?.failureText(for: error) ?? error.localizedDescription,
            )
        }

        override public func loadDidComplete(received _: Int, elapsed _: TimeInterval, failed: Bool) async {
            guard !failed else { return }
            if !visitRecorded {
                visitRecorded = true
                try? backend.recordVisit(path)
            }
            if isTruncated, !truncationReported {
                truncationReported = true
                BackendScreens.shell?.toast(String(localized: "Showing the first \(maximumItemCount) items", bundle: bundle))
            }
        }

        // MARK: - Opening

        private func open(_ entry: FileEntry) {
            guard let child = try? path.appending(entry.name) else { return }
            if entry.entersDirectory {
                navigationController?.pushViewController(FileServiceBrowserViewController(backend: backend, path: child), animated: true)
            } else {
                preview(entry, at: child)
            }
        }

        private func preview(_ entry: FileEntry, at child: ServicePath) {
            guard let shell = BackendScreens.shell else { return }
            if let size = entry.size, size > Self.previewSizeLimit {
                shell.alert(
                    title: String(localized: "File Too Large to Preview", bundle: bundle),
                    message: String(
                        localized: "“\(entry.name)” is \(Self.format(size)), over the \(Self.format(Self.previewSizeLimit)) preview limit. Save it to Fila instead.",
                        bundle: bundle,
                    ),
                )
                return
            }
            let item = FileLocation(backend: backend.id, path: child)
            previewTask?.cancel()
            pendingPreview = nil
            previewTask = Task { [weak self] in
                do {
                    let download = try await PreviewDownload(folder: shell.makeWorkspace(), name: entry.name)
                    try await shell.fetch(item, into: download.folder, named: entry.name)
                    try Task.checkCancellation()
                    self?.pendingPreview = download
                    self?.showPendingPreview()
                } catch {
                    guard !(error is CancellationError), !Task.isCancelled, let self else { return }
                    shell.alert(title: String(localized: "Could Not Download", bundle: bundle), message: shell.failureText(for: error))
                }
            }
        }

        /// A download that finishes while another screen is in front waits here for this one to return.
        private func showPendingPreview() {
            guard let download = pendingPreview, viewIfLoaded?.window != nil, navigationController?.topViewController === self else { return }
            pendingPreview = nil
            BackendScreens.shell?.preview(download.file, title: download.name, from: self) { _ = download }
        }

        override public func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            showPendingPreview()
        }

        private func save(_ entry: FileEntry) {
            guard let child = try? path.appending(entry.name), let shell = BackendScreens.shell else { return }
            let item = FileLocation(backend: backend.id, path: child)
            let picker = shell.saveDestinationPicker(fileName: entry.name) { [weak self] destination in
                guard let self else { return }
                let chosen = destination.lastPathComponent
                let name = chosen.isEmpty || chosen == "." || chosen == ".." ? entry.name : chosen
                shell.save(item, as: name, into: destination.deletingLastPathComponent().path, from: self)
            }
            shell.presentSheet(picker, from: self)
        }

        /// Owns the workspace of a downloaded file and removes it with the last reference.
        private final class PreviewDownload {
            let folder: URL
            let name: String
            var file: URL { folder.appendingPathComponent(name) }

            init(folder: URL, name: String) {
                self.folder = folder
                self.name = name
            }

            deinit { try? FileManager.default.removeItem(at: folder) }
        }

        static func detail(for entry: FileEntry) -> String? {
            var pieces: [String] = []
            if let size = entry.size, !entry.entersDirectory { pieces.append(format(size)) }
            if let modified = entry.modified { pieces.append(modified.formatted(date: .abbreviated, time: .shortened)) }
            return pieces.isEmpty ? nil : pieces.joined(separator: " · ")
        }

        static func format(_ bytes: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
    }

    extension FileServiceBrowserViewController: UICollectionViewDelegate {
        public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            collectionView.deselectItem(at: indexPath, animated: true)
            guard let entry = dataSource.itemIdentifier(for: indexPath) else { return }
            open(entry)
        }

        public func collectionView(
            _: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point _: CGPoint,
        ) -> UIContextMenuConfiguration? {
            guard let entry = dataSource.itemIdentifier(for: indexPath) else { return nil }
            holdsReloads = true
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                guard let self else { return nil }
                var children: [UIMenuElement] = []
                if entry.entersDirectory {
                    let child = try? path.appending(entry.name)
                    let favorite = child.map { self.favoritesSnapshot.contains($0) } ?? false
                    children.append(UIAction(
                        title: favorite ? String(localized: "Remove from Favorites", bundle: bundle) : String(localized: "Add to Favorites", bundle: bundle),
                        image: UIImage(systemName: favorite ? "star.slash" : "star"),
                    ) { [weak self] _ in
                        guard let self, let child else { return }
                        try? backend.setFavorite(child, included: !favorite)
                    })
                } else {
                    children.append(UIAction(title: String(localized: "Preview", bundle: bundle), image: UIImage(systemName: "eye")) { [weak self] _ in
                        self?.open(entry)
                    })
                    children.append(UIAction(title: String(localized: "Save to Fila…", bundle: bundle), image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in
                        self?.save(entry)
                    })
                }
                var transfer: [UIMenuElement] = []
                if let child = try? path.appending(entry.name), entry.kind == .file || entry.kind == .directory {
                    let location = FileLocation(backend: backend.id, path: child)
                    transfer.append(UIAction(title: String(localized: "Copy", bundle: bundle), image: UIImage(systemName: "doc.on.doc")) { _ in
                        BackendScreens.shell?.takeToClipboard([location], cut: false)
                    })
                    transfer.append(UIAction(title: String(localized: "Move", bundle: bundle), image: UIImage(systemName: "scissors")) { _ in
                        BackendScreens.shell?.takeToClipboard([location], cut: true)
                    })
                }
                return UIMenu(title: entry.name, children: [
                    UIMenu(options: .displayInline, children: children),
                    UIMenu(options: .displayInline, children: transfer),
                ])
            }
        }

        public func collectionView(
            _: UICollectionView, willEndContextMenuInteraction _: UIContextMenuConfiguration, animator _: UIContextMenuInteractionAnimating?,
        ) {
            holdsReloads = false
        }
    }

    extension FileServiceBrowserViewController: UICollectionViewDragDelegate, UICollectionViewDropDelegate {
        public func collectionView(_: UICollectionView, itemsForBeginning _: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
            guard let entry = dataSource.itemIdentifier(for: indexPath), entry.kind == .file || entry.kind == .directory,
                  let child = try? path.appending(entry.name) else { return [] }
            return [FileReference.remote(FileLocation(backend: backend.id, path: child)).dragItem()]
        }

        public func collectionView(
            _: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath indexPath: IndexPath?,
        ) -> UICollectionViewDropProposal {
            let operation = FileReference.proposal(for: session, into: .remote(dropTarget(at: indexPath)))
            return UICollectionViewDropProposal(operation: operation, intent: .insertIntoDestinationIndexPath)
        }

        public func collectionView(_: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
            BackendScreens.shell?.drop(coordinator.items.map(\.dragItem), into: dropTarget(at: coordinator.destinationIndexPath), from: self)
        }

        private func dropTarget(at indexPath: IndexPath?) -> FileLocation {
            if let indexPath, let entry = dataSource.itemIdentifier(for: indexPath), entry.entersDirectory,
               let child = try? path.appending(entry.name)
            {
                return FileLocation(backend: backend.id, path: child)
            }
            return FileLocation(backend: backend.id, path: path)
        }
    }
#endif
