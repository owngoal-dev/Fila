import FilaBackendKit
import FilaBackendUI
import FilaClient
import FilaProtocol
import FilaRemote
import UIKit

extension FileBrowserViewController {
    private var fileActions: FileActions {
        FileActions(presenter: self, directory: directory, removals: self)
    }

    func contextMenu(for node: FileNode) -> UIMenu {
        let path = path(of: node)
        var navigation: [UIMenuElement] = []
        if node.isNavigable, !isTrash {
            navigation.append(UIAction(title: String(localized: "Open in New Tab"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                self?.shell?.openInNewTab(path)
            })
        }
        if node.kind == .symbolicLink, !isTrash, let link = node.link {
            let broken = link.isBroken
            navigation.append(UIAction(
                title: String(localized: "Show Original"),
                subtitle: broken ? String(localized: "The original item no longer exists.") : nil,
                image: UIImage(systemName: "arrowshape.turn.up.right.circle"),
                attributes: broken ? .disabled : [],
            ) { [weak self] _ in
                guard let self, let original = originalPath(of: node) else { return }
                shell?.follow(link.resolvedKind == .directory ? .directory(original) : .reveal(original))
            })
        }
        return UIMenu(
            title: node.name,
            children: fileActions.menuElements(
                for: path,
                node: node,
                additional: navigation,
                select: isEditing ? nil : { [weak self] in self?.select(node) },
                preview: { [weak self] in self?.preview(node) },
            ),
        )
    }

    func selectionContextMenu() -> UIMenu? {
        let paths = selectedPaths()
        guard !paths.isEmpty else { return nil }
        let title = String(localized: "\(paths.count) items")
        if isTrash {
            let putBack = UIAction(title: String(localized: "Put Back"), image: UIImage(systemName: "arrow.uturn.backward")) { [weak self] _ in
                self?.putBack(paths)
            }
            let delete = UIAction(title: String(localized: "Delete Permanently"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                self?.delete(paths, permanently: true)
            }
            return UIMenu(title: title, children: FilaMenu.groups([putBack], [delete]))
        }
        let editing: [UIMenuElement] = [
            UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                self?.takeSelection(cut: false)
            },
            UIAction(title: String(localized: "Move"), image: UIImage(systemName: "scissors")) { [weak self] _ in
                self?.takeSelection(cut: true)
            },
            UIAction(title: String(localized: "Compress"), image: UIImage(systemName: "doc.zipper")) { [weak self] _ in
                guard let self else { return }
                FileActions(presenter: self, directory: directory).promptCompress(paths)
            },
        ]
        let delete = UIAction(title: FileActions.deleteTitle, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
            self?.delete(paths)
        }
        return UIMenu(title: title, children: FilaMenu.groups(editing, [delete]))
    }

    func emptyTrashAction() -> UIAction {
        let disabled = isTrash ? (items.isEmpty || isLoading) : !session.trashHasItems
        return UIAction(
            title: String(localized: "Empty Trash"),
            image: UIImage(systemName: "trash"),
            attributes: disabled ? [.destructive, .disabled] : .destructive
        ) { [weak self] _ in
            guard let self else { return }
            if isTrash {
                delete(items.map(path(of:)), permanently: true)
            } else {
                fileActions.emptyTrash()
            }
        }
    }

    func putBack(_ paths: [String]) { fileActions.putBack(paths) }

    func originalPath(of node: FileNode) -> String? {
        guard let target = node.link?.target, !target.isEmpty else { return nil }
        let joined = target.hasPrefix("/") ? target : (directory as NSString).appendingPathComponent(target)
        return URL(fileURLWithPath: joined).standardizedFileURL.path
    }

    func browserMenuElements(selectAction: UIAction, runningTasks: Int) -> [UIMenuElement] {
        let creation: [UIMenuElement] = isTrash ? [] : [newMenu()]
        let actions: [UIMenuElement] = [
            selectAction,
            favoriteToggleAction(keepsMenuOpen: true),
            UIAction(title: String(localized: "Open in New Tab"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                guard let self else { return }
                shell?.openInNewTab(directory)
            },
        ]
        let display: [UIMenuElement] = [
            layoutToggleAction(),
            compactLayoutToggleAction(),
            hiddenFilesToggleAction(),
            UIMenu(title: String(localized: "Sort By"), image: UIImage(systemName: "arrow.up.arrow.down"), children: sortMenuElements()),
        ]
        let narrow = traitCollection.horizontalSizeClass == .compact
        let isSandboxed = session.hello?.backend == .local(reach: .container)
        var tools: [UIMenuElement] = []
        if !narrow, !isSandboxed {
            tools.append(UIAction(title: String(localized: "Go to Path…"), image: UIImage(systemName: "arrow.right.circle")) { [weak self] _ in
                self?.promptGoToPath()
            })
        }
        if runningTasks > 0 {
            tools.append(UIAction(
                title: String(localized: "Tasks"),
                subtitle: String(localized: "\(runningTasks) in progress"),
                image: UIImage(systemName: "tray.and.arrow.down.fill"),
            ) { _ in TransfersViewController.presentAsSheet() })
        }
        tools.append(settingsMenuElement)
        return FilaMenu.groups(creation, actions, display, tools, [emptyTrashAction()])
    }

    private func layoutToggleAction() -> UIAction {
        let isList = session.layout(for: directory) == .list
        return UIAction(
            title: isList ? String(localized: "Show as List") : String(localized: "Show as Grid"),
            image: UIImage(systemName: isList ? "list.bullet" : "square.grid.2x2"),
            attributes: Self.staysOpenWhileToggling,
        ) { [weak self] _ in
            guard let self else { return }
            session.setLayout(isList ? .grid : .list, for: directory)
            viewPreferenceChanged(relayout: true)
            refreshMoreMenu()
        }
    }

    private func compactLayoutToggleAction() -> UIAction {
        let compact = AppPreferences.shared.usesCompactLayout
        return UIAction(
            title: String(localized: "Compact Layout"),
            image: UIImage(systemName: "rectangle.compress.vertical"),
            attributes: Self.staysOpenWhileToggling,
            state: compact ? .on : .off
        ) { [weak self] _ in
            guard let self else { return }
            AppPreferences.shared.usesCompactLayout = !compact
            viewPreferenceChanged(relayout: true)
            refreshMoreMenu()
        }
    }

    private func hiddenFilesToggleAction() -> UIAction {
        let shows = session.showsHidden
        return UIAction(
            title: String(localized: "Show Hidden Files"),
            image: UIImage(systemName: "eye"),
            attributes: Self.staysOpenWhileToggling,
            state: shows ? .on : .off,
        ) { [weak self] _ in
            guard let self else { return }
            session.setShowsHidden(!shows)
            viewPreferenceChanged(relayout: false)
            refreshMoreMenu()
        }
    }

    private static var staysOpenWhileToggling: UIMenuElement.Attributes {
        if #available(iOS 16.0, *) { return [.keepsMenuPresented] }
        return []
    }

    private func favoriteToggleAction(keepsMenuOpen: Bool = false) -> UIAction {
        let favorite = session.isFavorite(directory)
        return UIAction(
            title: favorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"),
            image: UIImage(systemName: favorite ? "star.slash" : "star"),
            attributes: keepsMenuOpen ? Self.staysOpenWhileToggling : [],
        ) { [weak self] _ in
            guard let self else { return }
            session.toggleFavorite(directory)
            if keepsMenuOpen { refreshMoreMenu() }
        }
    }

    func makeCurrentCrumbMenu() -> UIMenu {
        var top: [UIMenuElement] = []
        if session.hello?.backend != .local(reach: .container) {
            top.append(UIAction(title: String(localized: "Go to Path…")) { [weak self] _ in self?.promptGoToPath() })
        }
        top.append(UIDeferredMenuElement.uncached { [weak self] in $0(self.map { [$0.favoriteToggleAction()] } ?? []) })
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: top),
            UIMenu(options: .displayInline, children: [
                FilaMenu.favoriteItems { [weak self] in self?.open(directory: $0) },
            ]),
        ])
    }

    func makeCurrentCrumbPlacesMenu() -> UIMenu {
        UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                completion(FilaMenu.placeActions(
                    open: { [weak self] in self?.open(directory: $0) },
                    openLocation: { [weak self] in self?.openLocation($0) },
                ))
            },
        ])
    }

    private func openLocation(_ location: BackendLocation) {
        if let screen = SidebarLocation.screen(for: location) { shell?.replace(screen) }
    }

    func sortMenuElements() -> [UIMenuElement] {
        let titles: [FileSortKey: String] = [
            .name: String(localized: "Name"),
            .date: String(localized: "Date"),
            .size: String(localized: "Size"),
            .kind: String(localized: "Kind"),
        ]
        let keys = FileSortKey.allCases.map { key in
            UIAction(title: titles[key] ?? key.rawValue, state: session.sortKey == key ? .on : .off) { [weak self] _ in
                guard let self else { return }
                session.setSort(key: key, ascending: session.sortAscending)
                viewPreferenceChanged(relayout: false)
            }
        }
        let directions = [true, false].map { ascending in
            UIAction(
                title: ascending ? String(localized: "Ascending") : String(localized: "Descending"),
                state: session.sortAscending == ascending ? .on : .off,
            ) { [weak self] _ in
                guard let self else { return }
                session.setSort(key: session.sortKey, ascending: ascending)
                viewPreferenceChanged(relayout: false)
            }
        }
        let foldersFirst = UIAction(
            title: String(localized: "Keep Folders on Top"),
            image: UIImage(systemName: "folder"),
            attributes: Self.staysOpenWhileToggling,
            state: session.foldersFirst ? .on : .off,
        ) { [weak self] _ in
            guard let self else { return }
            session.setFoldersFirst(!session.foldersFirst)
            viewPreferenceChanged(relayout: false)
            refreshMoreMenu()
        }
        return [
            UIMenu(options: [.displayInline, .singleSelection], children: keys),
            UIMenu(options: [.displayInline, .singleSelection], children: directions),
            UIMenu(options: .displayInline, children: [foldersFirst]),
        ]
    }

    func newMenu() -> UIMenu {
        UIMenu(title: String(localized: "New"), image: UIImage(systemName: "plus"), children: FilaMenu.groups([
            UIAction(title: String(localized: "Folder"), image: UIImage(systemName: "folder.badge.plus")) { [weak self] _ in self?.promptCreate(.directory) },
            UIAction(title: String(localized: "Text File"), image: UIImage(systemName: "doc.badge.plus")) { [weak self] _ in self?.promptCreate(.emptyFile) },
            UIAction(title: String(localized: "Symbolic Link"), image: UIImage(systemName: "arrowshape.turn.up.right")) { [weak self] _ in self?.promptCreateLink() },
        ], [
            UIAction(title: String(localized: "Import Photos…"), image: UIImage(systemName: "photo.on.rectangle")) { [weak self] _ in self?.importPhotos() },
            UIAction(title: String(localized: "Import Files…"), image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in self?.importDocuments() },
            UIAction(title: String(localized: "Download from URL…"), image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in self?.promptDownload() },
        ]))
    }

    // MARK: - Operations & Prompts

    func takeSelection(cut: Bool) {
        let paths = selectedPaths()
        guard !paths.isEmpty else { return }
        FileClipboard.shared.take(paths, cut: cut)
        setEditing(false, animated: true)
    }

    func paste(mode: TransferMode) {
        guard !isTrash, !FileClipboard.shared.isEmpty else { return }
        recordDirectoryUse()
        ClipboardPaste.paste(into: .local(directory), mode: mode, from: self)
    }

    func delete(_ paths: [String], permanently: Bool = false) {
        fileActions.delete(paths, permanently: permanently)
    }

    func presentSearch() {
        recordDirectoryUse()
        navigationController?.pushViewController(SearchViewController(root: directory, scope: .folder), animated: true)
    }

    func promptCreate(_ template: NodeTemplate) {
        guard !isTrash else { return }
        recordDirectoryUse()
        prompt(
            title: template == .directory ? String(localized: "New Folder") : String(localized: "New Text File"),
            message: String(localized: "Enter a name for the new item in this folder."),
            placeholder: template == .directory ? String(localized: "Folder name") : String(localized: "File name"),
            initial: template == .directory ? "" : String(localized: "Untitled.txt"),
            confirm: String(localized: "Create"),
        ) { [weak self] name in
            guard let self, !name.isEmpty else { return }
            guard FileActions.isItemName(name) else { return FileActions.refuseName(name) }
            let path = path(ofName: name)
            run { try await $0.create(template, at: path) }
        }
    }

    func promptCreateLink() {
        let picker = SaveDestinationViewController(picksFiles: true, link: session.link) { [weak self] target in
            self?.prompt(
                title: String(localized: "New Symbolic Link"),
                message: String(localized: "Enter a name for the link to the item you chose."),
                placeholder: String(localized: "Link name"),
                initial: target.lastPathComponent,
                confirm: String(localized: "Create"),
            ) { [weak self] name in
                guard let self, !name.isEmpty else { return }
                guard FileActions.isItemName(name) else { return FileActions.refuseName(name) }
                let path = path(ofName: name)
                run { try await $0.create(.symbolicLink(target: target.path), at: path) }
            }
        }
        presentAsSheet(UINavigationController(rootViewController: picker))
    }

    func download(pasted text: String) {
        guard let url = URLDownload.link(in: text) else { return promptDownload(initial: text) }
        session.operations.download(url, into: downloadDirectory)
    }

    func promptDownload(initial: String = "https://") {
        prompt(
            title: String(localized: "Download from URL"),
            message: downloadDirectory == directory
                ? String(localized: "Enter an http or https URL. The file is saved in this folder.")
                : String(localized: "Enter an http or https URL. This folder is read-only, so the file is saved in Inbox."),
            placeholder: String(localized: "URL"),
            initial: initial,
            confirm: String(localized: "Download"),
        ) { [weak self] text in
            guard let self, let url = URLDownload.link(in: text) else { return }
            session.operations.download(url, into: downloadDirectory)
        }
    }

    @objc private func handleTitleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, navigationController?.topViewController === self,
              session.hello?.backend != .local(reach: .container),
              let bar = gesture.view else { return }
        let point = gesture.location(in: bar)
        guard ((bar.bounds.width / 4) ..< (bar.bounds.width * 3 / 4)).contains(point.x),
              !(bar.hitTest(point, with: nil) is UIControl) else { return }
        promptGoToPath()
    }

    func installTitleLongPress() {
        guard titleLongPress == nil, let bar = navigationController?.navigationBar else { return }
        let press = UILongPressGestureRecognizer(target: self, action: #selector(handleTitleLongPress(_:)))
        bar.addGestureRecognizer(press)
        titleLongPress = press
    }

    func promptGoToPath() {
        promptForPath(initial: directory) { [weak self] in self?.open(directory: $0) }
    }

    private func prompt(
        title: String,
        message: String,
        placeholder: String,
        initial: String,
        confirm: String,
        handler: @escaping (String) -> Void,
    ) {
        present(UIAlertController.input(
            title: title,
            message: message,
            placeholder: placeholder,
            text: initial,
            confirmTitle: confirm,
            literal: true,
            onConfirm: handler,
        ), animated: true)
    }

    private func run(_ body: @escaping (any LocalFileAccess) async throws -> Void) {
        Task { [weak self] in
            guard let self else { return }
            do { try await session.perform(body) } catch let failure as FilaFailure { self.report(failure) } catch {}
            reload()
        }
    }
}
