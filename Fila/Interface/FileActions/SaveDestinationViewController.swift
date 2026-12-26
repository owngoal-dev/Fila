import FilaBackendUI
import FilaClient
import FilaProtocol
import SnapKit
import Then
import UIKit

final class SaveDestinationViewController: UIViewController {
    private final class Selection {
        var name: String?
        let message: String?
        let picksFiles: Bool
        let fileTypes: Set<String>?
        let confirm: (URL) -> Void

        init(fileName: String?, message: String?, picksFiles: Bool, fileTypes: Set<String>?, confirm: @escaping (URL) -> Void) {
            name = fileName
            self.message = message
            self.picksFiles = picksFiles
            self.fileTypes = fileTypes
            self.confirm = confirm
        }
    }

    private enum Availability { case ready, unavailable, creatingFolder }

    private let directory: URL
    private let link: any LocalFileAccess
    private let selection: Selection
    private let pathBar = PathBarView()
    private let list = UICollectionView(
        frame: .zero,
        collectionViewLayout: UICollectionViewCompositionalLayout.list(using: UICollectionLayoutListConfiguration(appearance: .plain)),
    )
    private let rowCell = UICollectionView.CellRegistration<IconRowCell, FileNode> { cell, _, node in cell.configure(node) }
    private let nameField = UITextField()
    private var folders: [FileNode] = []
    private lazy var dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: list) { [weak self] list, indexPath, name in
        guard let self, let node = folders.first(where: { $0.name == name }) else { return nil }
        return list.dequeueConfiguredReusableCell(using: rowCell, for: indexPath, item: node)
    }

    private var work: Task<Void, Never>?
    private var availability: Availability = .unavailable

    private lazy var cancelItem = UIBarButtonItem.icon(systemName: "xmark", label: String(localized: "Cancel")) { [weak self] in
        self?.cancel()
    }
    private lazy var confirmItem = UIBarButtonItem.icon(
        systemName: "checkmark",
        label: selection.picksFiles ? String(localized: "Choose This Folder") : String(localized: "Save Here"),
        style: .done,
    ) { [weak self] in self?.commit() }
    private lazy var menuItem = UIBarButtonItem.icon(systemName: "ellipsis", label: String(localized: "More"), menu: UIMenu())

    convenience init(
        directory: URL? = nil,
        fileName: String? = nil,
        message: String? = nil,
        picksFiles: Bool = false,
        fileTypes: Set<String>? = nil,
        link: any LocalFileAccess,
        confirm: @escaping (URL) -> Void,
    ) {
        self.init(
            directory: directory ?? Self.startingDirectory(forSaving: !picksFiles && fileTypes == nil),
            link: link,
            selection: Selection(
                fileName: fileName,
                message: message,
                picksFiles: picksFiles || fileTypes != nil,
                fileTypes: fileTypes,
                confirm: confirm,
            ),
            isRoot: true,
        )
    }

    private init(directory: URL, link: any LocalFileAccess, selection: Selection, isRoot: Bool = false) {
        self.directory = directory
        self.link = link
        self.selection = selection
        super.init(nibName: nil, bundle: nil)
        title = selection.fileTypes != nil ? String(localized: "Choose Audio File")
            : selection.picksFiles ? String(localized: "Choose Link Target") : String(localized: "Save To")
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.leftBarButtonItem = isRoot ? cancelItem : nil
        refreshActions()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    deinit { work?.cancel() }

    private static func startingDirectory(forSaving: Bool) -> URL {
        let last = URL(fileURLWithPath: FileSession.shared.lastDirectoryPath, isDirectory: true)
        guard forSaving, isReadOnly(last), let inbox = FileSession.shared.local.environment.inboxDirectory else { return last }
        return URL(fileURLWithPath: inbox, isDirectory: true)
    }

    /// `statfs` follows `/var` and `/tmp` to the writable volume; URL resource values describe the link itself.
    private static func isReadOnly(_ url: URL) -> Bool {
        var volume = statfs()
        return statfs(url.path, &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(filesChanged), name: .filaJobFinished, object: nil)
        view.backgroundColor = .systemBackground
        pathBar.setCrumbs(PathBarView.localCrumbs(for: directory.path))
        pathBar.onSelect = { [weak self] in self?.showAncestor(URL(fileURLWithPath: $0.target, isDirectory: true)) }

        list.do {
            $0.refreshControl = UIRefreshControl()
            $0.refreshControl?.addTarget(self, action: #selector(filesChanged), for: .valueChanged)
            $0.alwaysBounceVertical = true
            $0.delegate = self
            $0.dataSource = dataSource
            $0.keyboardDismissMode = .onDrag
            $0.contentInsetAdjustmentBehavior = .never
        }

        let stack = UIStackView(arrangedSubviews: [pathBar, list]).then { $0.axis = .vertical }
        view.addSubview(stack)
        if selection.name != nil || selection.message != nil {
            let form = UIStackView().then {
                $0.axis = .vertical
                $0.spacing = FilaUI.Spacing.small
                $0.isLayoutMarginsRelativeArrangement = true
                $0.directionalLayoutMargins = .init(
                    top: FilaUI.Spacing.medium, leading: FilaUI.Spacing.large,
                    bottom: FilaUI.Spacing.medium, trailing: FilaUI.Spacing.large,
                )
                $0.backgroundColor = .secondarySystemBackground
            }
            if selection.name != nil {
                nameField.do {
                    $0.placeholder = String(localized: "Name")
                    $0.accessibilityLabel = $0.placeholder
                    $0.font = .preferredFont(forTextStyle: .body)
                    $0.adjustsFontForContentSizeCategory = true
                    $0.borderStyle = .roundedRect
                    $0.autocapitalizationType = .none
                    $0.autocorrectionType = .no
                    $0.smartQuotesType = .no
                    $0.smartDashesType = .no
                    $0.clearButtonMode = .whileEditing
                    $0.returnKeyType = .done
                    $0.addTarget(self, action: #selector(nameChanged), for: .editingChanged)
                    $0.addTarget(self, action: #selector(commit), for: .editingDidEndOnExit)
                }
                nameField.snp.makeConstraints { $0.height.greaterThanOrEqualTo(FilaUI.minimumTapTarget) }
                form.addArrangedSubview(nameField)
            }
            if let message = selection.message {
                form.addArrangedSubview(UILabel().then {
                    $0.text = message
                    $0.font = .preferredFont(forTextStyle: .footnote)
                    $0.adjustsFontForContentSizeCategory = true
                    $0.textColor = .secondaryLabel
                    $0.numberOfLines = 0
                })
            }
            stack.addArrangedSubview(form)
            let formBackground = UIView().then { $0.backgroundColor = .secondarySystemBackground }
            view.insertSubview(formBackground, belowSubview: stack)
            formBackground.snp.makeConstraints {
                $0.top.equalTo(form.snp.top)
                $0.leading.trailing.bottom.equalToSuperview()
            }
        }
        pathBar.snp.makeConstraints { $0.height.equalTo(FilaUI.minimumTapTarget) }
        stack.snp.makeConstraints {
            $0.top.leading.trailing.equalTo(view.safeAreaLayoutGuide)
            $0.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        nameField.text = selection.name
        load()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        rememberDirectory()
    }

    @objc private func filesChanged() {
        if viewIfLoaded?.window != nil { load() }
    }

    private func rememberDirectory() {
        guard availability == .ready, viewIfLoaded?.window != nil,
              navigationController?.topViewController === self else { return }
        FileSession.shared.setLastDirectory(directory.path)
    }

    private func refreshActions() {
        let refusesItems = FileActions.isTrashDestination(directory.path) || Self.isReadOnly(directory)
        let creating = availability == .creatingFolder
        confirmItem.isEnabled = availability == .ready && !(refusesItems && !selection.picksFiles)
            && (selection.name.map(FilaGuard.isComponent) ?? true)
        cancelItem.isEnabled = !creating
        menuItem.isEnabled = !creating
        menuItem.menu = UIMenu(children: FilaMenu.groups([
            UIMenu(
                title: String(localized: "Go"),
                image: UIImage(systemName: "arrow.right.circle"),
                children: FilaMenu.destinations(
                    goToPath: { [weak self] in self?.promptGoToPath() },
                    open: { [weak self] in self?.showAncestor(URL(fileURLWithPath: $0, isDirectory: true)) },
                    openLocation: nil,
                ),
            ),
            UIAction(
                title: String(localized: "New Folder"),
                image: UIImage(systemName: "folder.badge.plus"),
                attributes: availability == .ready && !refusesItems ? [] : .disabled,
            ) { [weak self] _ in self?.promptNewFolder() },
        ], [
            UIAction(title: String(localized: "Cancel"), image: UIImage(systemName: "xmark")) { [weak self] _ in self?.cancel() },
        ]))
        navigationItem.rightBarButtonItems = selection.fileTypes == nil ? [confirmItem, menuItem] : [menuItem]
        navigationItem.hidesBackButton = creating
        list.isUserInteractionEnabled = !creating
        pathBar.isUserInteractionEnabled = !creating
        nameField.isEnabled = !creating
        if navigationController?.topViewController === self {
            navigationController?.isModalInPresentation = creating
            navigationController?.interactivePopGestureRecognizer?.isEnabled = !creating
        }
    }

    private func load() {
        work?.cancel()
        availability = .unavailable
        if dataSource.snapshot().sectionIdentifiers.isEmpty {
            list.backgroundView = StatusView(content: .loading(String(localized: "Reading Folder…")))
        }
        refreshActions()
        let link = link, path = directory.path
        work = Task { [weak self] in
            var cursor: UInt64 = 0
            defer {
                if cursor != 0 {
                    let open = cursor
                    Task { try? await link.closeDirectory(cursor: open) }
                }
            }
            do {
                var received: [FileNode] = []
                repeat {
                    let page = try await link.list(directory: path, cursor: cursor)
                    cursor = page.cursor
                    guard !Task.isCancelled, let self else { return }
                    received.append(contentsOf: page.entries.filter { node in
                        if node.isNavigable { return true }
                        if let types = self.selection.fileTypes {
                            return node.kind == .regular && types.contains((node.name as NSString).pathExtension.lowercased())
                        }
                        return selection.picksFiles
                    })
                } while cursor != 0
                guard let self, !Task.isCancelled else { return }
                var seen: Set<String> = []
                folders = received.filter { seen.insert($0.name).inserted }.sorted {
                    $0.isNavigable != $1.isNavigable ? $0.isNavigable : $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
                snapshot.appendSections([0])
                snapshot.appendItems(folders.map(\.name))
                let existing = Set(dataSource.snapshot().itemIdentifiers)
                snapshot.reconfigureItems(snapshot.itemIdentifiers.filter(existing.contains))
                dataSource.apply(snapshot, animatingDifferences: true, completion: nil)
                guard !Task.isCancelled else { return }
                list.refreshControl?.endRefreshing()
                availability = .ready
                rememberDirectory()
                if folders.isEmpty {
                    let title: String = if selection.fileTypes != nil {
                        String(localized: "No audio files. Choose a different folder.")
                    } else {
                        selection.picksFiles
                            ? String(localized: "This folder is empty. You can still choose it.")
                            : String(localized: "No subfolders. You can still save here.")
                    }
                    list.backgroundView = StatusView(content: .message(symbol: "folder", title: title))
                } else {
                    list.backgroundView = nil
                }
                refreshActions()
            } catch {
                guard !Task.isCancelled, let self else { return }
                list.refreshControl?.endRefreshing()
                availability = .unavailable
                if folders.isEmpty {
                    list.backgroundView = StatusView(content: .message(
                        symbol: "exclamationmark.triangle",
                        title: String(localized: "Unable to Read Folder"),
                        detail: FailureMessage.text(for: error),
                    ))
                }
                refreshActions()
            }
        }
    }

    private func showAncestor(_ url: URL) {
        view.endEditing(true)
        guard let navigation = navigationController else { return }
        if let existing = navigation.viewControllers.first(where: { ($0 as? SaveDestinationViewController)?.directory.path == url.path }) {
            navigation.popToViewController(existing, animated: true)
        } else {
            navigation.setViewControllers([SaveDestinationViewController(directory: url, link: link, selection: selection, isRoot: true)], animated: false)
        }
    }

    private func open(_ url: URL) {
        view.endEditing(true)
        navigationController?.pushViewController(SaveDestinationViewController(directory: url, link: link, selection: selection), animated: true)
    }

    @objc private func nameChanged() {
        selection.name = nameField.text ?? ""
        refreshActions()
    }

    private func promptNewFolder() {
        present(UIAlertController.input(
            title: String(localized: "New Folder"),
            message: String(localized: "The folder is created in the current location."),
            placeholder: String(localized: "Folder name"),
            text: "",
            confirmTitle: String(localized: "Create"),
            literal: true,
        ) { [weak self] name in
            guard let self else { return }
            guard FilaGuard.isComponent(name) else {
                presentMessage(
                    String(localized: "Unable to Create Folder"),
                    message: String(localized: "Enter a folder name without slashes. “.” and “..” cannot be used."),
                )
                return
            }
            createFolder(named: name)
        }, animated: true)
    }

    private func promptGoToPath() {
        present(UIAlertController.input(
            title: String(localized: "Go to Path"),
            message: String(localized: "Enter an absolute path, starting with a slash."),
            placeholder: String(localized: "Absolute path"),
            text: directory.path,
            confirmTitle: String(localized: "Go"),
            literal: true,
        ) { [weak self] path in
            guard let self, path.hasPrefix("/") else { return }
            showAncestor(URL(fileURLWithPath: path, isDirectory: true))
        }, animated: true)
    }

    private func createFolder(named name: String) {
        work?.cancel()
        availability = .creatingFolder
        refreshActions()
        // Use NSString so Foundation does not NFD-decompose the typed name.
        let path = (directory.path as NSString).appendingPathComponent(name)
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let link = link
        work = Task { [weak self] in
            do {
                try await link.create(.directory, at: path)
                guard let self else { return }
                load()
                if viewIfLoaded?.window != nil, navigationController?.topViewController === self { open(url) }
            } catch {
                guard let self else { return }
                availability = .ready
                refreshActions()
                presentMessage(String(localized: "Unable to Create Folder"), message: FailureMessage.text(for: error, whileWriting: true))
            }
        }
    }

    @objc private func cancel() { dismiss(animated: true) }

    @objc private func commit() {
        guard selection.fileTypes == nil, confirmItem.isEnabled else { return }
        confirmItem.isEnabled = false
        work?.cancel()
        let destination = selection.name.map { directory.appendingPathComponent($0, isDirectory: false) } ?? directory
        dismiss(animated: true) { [selection] in selection.confirm(destination) }
    }
}

extension SaveDestinationViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let name = dataSource.itemIdentifier(for: indexPath),
              let node = folders.first(where: { $0.name == name }) else { return }
        guard node.isNavigable else {
            work?.cancel()
            let chosen = directory.appendingPathComponent(node.name, isDirectory: false)
            dismiss(animated: true) { [selection] in selection.confirm(chosen) }
            return
        }
        open(directory.appendingPathComponent(node.name, isDirectory: true))
    }
}
