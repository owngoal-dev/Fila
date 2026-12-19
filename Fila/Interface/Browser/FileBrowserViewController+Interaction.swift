import FilaBackendKit
import FilaBackendUI
import FilaProtocol
import PhotosUI
import SnapKit
import Then
import UIKit
import UniformTypeIdentifiers

// MARK: - Navigation

extension FileBrowserViewController {
    func path(of node: FileNode) -> String { path(ofName: node.name) }
    func path(ofName name: String) -> String { directory == "/" ? "/" + name : directory + "/" + name }

    func open(directory path: String) {
        guard let navigation = navigationController else { return }
        if let existing = navigation.viewControllers.last(where: { ($0 as? FileBrowserViewController)?.directory == path }) {
            navigation.popToViewController(existing, animated: true)
            return
        }
        if let tabs = navigation as? TabNavigationController,
           tabs.pendingPushes.contains(where: { ($0 as? FileBrowserViewController)?.directory == path })
        {
            return
        }
        if (path as NSString).deletingLastPathComponent != directory, let shell {
            shell.open(path)
            return
        }
        navigation.pushViewController(FileBrowserViewController(directory: path), animated: true)
    }

    func open(_ node: FileNode) {
        guard !isTrash else { return }
        if !node.isNavigable, FileActions.extractsOnTap(node.name) {
            FileActions(presenter: self, directory: directory).extract(path(of: node))
            return
        }
        preview(node)
    }

    func preview(_ node: FileNode) {
        guard !isTrash else { return }
        if node.isNavigable { return open(directory: path(of: node)) }
        recordDirectoryUse()
        let rows = visible, directory = directory
        Task {
            let gallery = await ImageGallery.collect(rows, in: directory, around: node.name)
            await openFile(at: path(of: node), session: session, gallery: gallery)
        }
    }
}

// MARK: - Collection View

extension FileBrowserViewController: UICollectionViewDelegate {
    func collectionView(_: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        dataSource.itemIdentifier(for: indexPath) != nil
    }

    func collectionView(_: UICollectionView, didBeginMultipleSelectionInteractionAt _: IndexPath) {
        setEditing(true, animated: true)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard !isEditing else { recordDirectoryUse(); updateChrome(); return }
        collectionView.deselectItem(at: indexPath, animated: true)
        if let node = dataSource.itemIdentifier(for: indexPath) { open(node) }
    }

    func collectionView(_: UICollectionView, didDeselectItemAt _: IndexPath) {
        if isEditing { updateChrome() }
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        guard let node = dataSource.itemIdentifier(for: indexPath) else { return nil }
        if isEditing {
            guard collectionView.indexPathsForSelectedItems?.contains(indexPath) == true else { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                self?.selectionContextMenu()
            }
        }
        let path = path(of: node)
        let decoration = node.kind == .directory ? appFolders[node.name] : nil
        return UIContextMenuConfiguration(identifier: node.name as NSString, previewProvider: {
            decoration.map { FolderDecorationPreviewViewController(path: path, decoration: $0) }
        }) { [weak self] _ in self?.contextMenu(for: node) }
    }

    func collectionView(_: UICollectionView, willDisplayContextMenu _: UIContextMenuConfiguration, animator _: UIContextMenuInteractionAnimating?) {
        recordDirectoryUse()
    }

    func collectionView(_: UICollectionView, willEndContextMenuInteraction _: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        holdsReloads = true
        guard let animator else { return contextMenuDidClose() }
        animator.addCompletion { [weak self] in self?.contextMenuDidClose() }
    }

    func collectionView(_: UICollectionView, previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        removalDismissalPreview(for: configuration)
    }

    func collectionView(_: UICollectionView, willPerformPreviewActionForMenuWith _: UIContextMenuConfiguration, animator: UIContextMenuInteractionCommitAnimating) {
        guard let preview = animator.previewViewController as? FolderDecorationPreviewViewController else { return }
        animator.addCompletion { [weak self] in
            guard let self, viewIfLoaded?.window != nil, navigationController?.topViewController === self else { return }
            open(directory: preview.path)
        }
    }
}

// MARK: - Removal Tracking

extension FileBrowserViewController: RemovalTracking {
    func removalWillStart(_ paths: [String]) {
        let names = names(in: paths)
        guard !names.isEmpty else { return }
        removingNames.formUnion(names)
        for name in names { removedNames[name] = nil }
        if holdsReloads { rearrangesWhenMenuCloses = true } else { rearrange(animated: true) }
    }

    func removalDidEnd(_ paths: [String]) {
        let names = names(in: paths)
        guard !names.isEmpty else { return }
        for name in names where removingNames.remove(name) != nil { removedNames[name] = listingGeneration }
        reload()
    }

    func listingDidComplete(generation: Int) {
        let cleared = Set(removedNames.filter { $0.value < generation }.keys)
        guard !cleared.isEmpty else { return }
        for name in cleared { removedNames[name] = nil }
        if items.contains(where: { cleared.contains($0.name) }) { rearrange(animated: true) }
    }

    func contextMenuDidClose() {
        holdsReloads = false
        guard rearrangesWhenMenuCloses else { return }
        rearrangesWhenMenuCloses = false
        rearrange(animated: true)
    }

    func removalDismissalPreview(for configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        // Guard `cell.window != nil`: menu actions like Open in New Tab can detach the page before dismissal.
        guard let name = configuration.identifier as? String,
              let index = visible.firstIndex(where: { $0.name == name }),
              let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)),
              cell.window != nil else { return nil }
        guard removingNames.contains(name) || removedNames[name] != nil else { return UITargetedPreview(view: cell) }
        let parameters = UIPreviewParameters().then { $0.backgroundColor = .clear }
        let target = UIPreviewTarget(container: collectionView, center: cell.center, transform: CGAffineTransform(scaleX: 0.2, y: 0.2))
        return UITargetedPreview(view: UIView(frame: cell.bounds), parameters: parameters, target: target)
    }

    private func names(in paths: [String]) -> Set<String> {
        Set(paths.compactMap { candidate in
            let name = (candidate as NSString).lastPathComponent
            return path(ofName: name) == candidate ? name : nil
        })
    }
}

// MARK: - Drag and Drop

extension FileBrowserViewController: UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    func collectionView(_: UICollectionView, itemsForBeginning _: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard !isTrash, let node = dataSource.itemIdentifier(for: indexPath) else { return [] }
        recordDirectoryUse()
        let path = path(of: node)
        return [FileReference.local(path).dragItem(NSItemProvider(object: path as NSString))]
    }

    func collectionView(_: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath indexPath: IndexPath?) -> UICollectionViewDropProposal {
        let target = dropTarget(at: indexPath)
        guard !isTrash, !FileActions.isTrashDestination(target) else { return UICollectionViewDropProposal(operation: .forbidden) }
        return UICollectionViewDropProposal(operation: FileReference.proposal(for: session, into: .local(target)), intent: .insertIntoDestinationIndexPath)
    }

    func collectionView(_: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        let target = dropTarget(at: coordinator.destinationIndexPath)
        guard !isTrash, !FileActions.isTrashDestination(target) else { return }
        recordDirectoryUse()
        FileDrop.receive(coordinator.items.map(\.dragItem), into: .local(target), from: self)
    }

    private func dropTarget(at indexPath: IndexPath?) -> String {
        if let indexPath, let node = dataSource.itemIdentifier(for: indexPath), node.isNavigable { return path(of: node) }
        return directory
    }
}

// MARK: - Import

extension FileBrowserViewController: UIDocumentPickerDelegate, PHPickerViewControllerDelegate {
    func importDocuments() {
        guard !isTrash else { return }
        recordDirectoryUse()
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true).then {
            $0.delegate = self
            $0.allowsMultipleSelection = true
        }
        anchor(picker, to: view)
        present(picker, animated: true)
    }

    func importPhotos() {
        guard !isTrash else { return }
        recordDirectoryUse()
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 0
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        controller.dismiss(animated: true) { [self] in
            importSelection(count: urls.count) { try await FileImport.document(urls[$0], into: $1) }
        }
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true) { [self] in
            importSelection(count: results.count) { try await FileImport.item(results[$0].itemProvider, conformingTo: [.image], into: $1)() }
        }
    }

    private func importSelection(count: Int, prepare: @escaping @MainActor (Int, URL) async throws -> URL) {
        guard count > 0, !isTrash else { return }
        Task { await FileDelivery.importFiles(count: count, into: .local(directory), from: self, prepare: prepare) }
    }
}

// MARK: - Folder Decoration Peek

private final class FolderDecorationPreviewViewController: UIViewController {
    let path: String
    private let decoration: FolderDecoration

    init(path: String, decoration: FolderDecoration) {
        self.path = path
        self.decoration = decoration
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let artwork = SystemCapabilities.applicationArtwork
        let image = UIImageView(image: artwork?.cachedIcon(for: decoration.applicationIdentifier) ?? artwork?.placeholder).then {
            $0.contentMode = .scaleAspectFit
            $0.tintColor = .systemBrown
            $0.isAccessibilityElement = false
        }
        if let artwork {
            Task { [weak image, id = decoration.applicationIdentifier] in image?.image = await artwork.icon(for: id) }
        }
        let makeLabel: (UIFont, UIColor, String?) -> UILabel = { font, color, text in
            UILabel().then {
                $0.font = font
                $0.textColor = color
                $0.text = text
                $0.adjustsFontForContentSizeCategory = true
                $0.textAlignment = .center
                $0.numberOfLines = 0
            }
        }
        let name = makeLabel(.preferredFont(forTextStyle: .headline), .systemBrown, decoration.name)
        let detail = makeLabel(.preferredFont(forTextStyle: .subheadline), .secondaryLabel, decoration.detail).then {
            $0.isHidden = decoration.detail == nil
        }
        let location = makeLabel(FilaUI.Font.monospacedFootnote, .secondaryLabel, path)
        let stack = UIStackView(arrangedSubviews: [image, name, detail, location]).then {
            $0.axis = .vertical
            $0.alignment = .center
            $0.spacing = FilaUI.Spacing.medium
        }
        view.addSubview(stack)
        image.snp.makeConstraints { $0.size.equalTo(96) }
        let inset = FilaUI.Spacing.large
        stack.snp.makeConstraints {
            $0.top.leading.trailing.equalToSuperview().inset(inset)
            $0.bottom.lessThanOrEqualToSuperview().inset(inset)
        }
        let size = stack.systemLayoutSizeFitting(
            CGSize(width: 320 - 2 * inset, height: 0),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel,
        )
        preferredContentSize = CGSize(width: 320, height: size.height + 2 * inset)
    }
}
