import FilaCore
import Then
import UIKit

final class MusicTrackViewController: TabContentTableViewController, TabContentDecorationSource {
    private let track: MusicLibraryTrack
    private let root: PathBarView.Crumb
    private let delete: (MusicTrackViewController) -> Void
    private var details: MusicLibraryEditor.Details?
    private var isSaving = false
    private var load: Task<Void, Never>?
    private var bundle: Bundle { MusicLibraryBackend.bundle }

    init(track: MusicLibraryTrack, root: PathBarView.Crumb, delete: @escaping (MusicTrackViewController) -> Void) {
        self.delete = delete
        self.track = track
        self.root = root
        super.init(style: .insetGrouped)
        title = track.title.isEmpty ? String(localized: "Song Details", bundle: bundle) : track.title
        trailingNavigationItems = [Self.actionsItem(menu: UIMenu(children: [
            UIMenu(options: .displayInline, children: [
                UIAction(title: String(localized: "Export", bundle: bundle), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                    self?.exportMusic()
                },
            ]),
            UIMenu(options: .displayInline, children: [
                UIAction(title: String(localized: "Delete from Library", bundle: bundle), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                    guard let self, !isSaving else { return }
                    delete(self)
                },
            ]),
            settingsMenuElement,
        ]))]
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { load?.cancel() }

    func decorationCrumbs(for _: TabContentViewController) -> [PathBarView.Crumb] {
        [root, PathBarView.Crumb(title: title ?? "", target: track.id.description, icon: MusicArtworkView.placeholder)]
    }

    func tabContent(_: TabContentViewController, didSelectDecorationCrumb _: PathBarView.Crumb) {
        guard let navigation = navigationController,
              let list = navigation.viewControllers.last(where: { $0 is MusicLibraryViewController }) else { return }
        navigation.popToViewController(list, animated: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Field")
        tableView.register(MusicTrackPreviewCell.self, forCellReuseIdentifier: "Preview")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard !isSaving else { return }
        reload()
    }

    // MARK: - Actions

    private func exportMusic() {
        guard !isSaving, let shell = BackendScreens.shell else { return }
        Task { [self] in
            do {
                let path = try await MusicLibraryEditor.shared.exportPath(id: track.id)
                guard viewIfLoaded?.window != nil else { return }
                let name = MusicLibraryEditor.exportName(title: details?.values[.title] ?? track.title, sourcePath: path)
                let picker = shell.saveDestinationPicker(fileName: name) { [weak self] in self?.exportMusic(from: path, to: $0) }
                shell.presentSheet(picker, from: self)
            } catch {
                shell.alert(title: String(localized: "Unable to Export", bundle: bundle), message: error.localizedDescription)
            }
        }
    }

    private func exportMusic(from path: String, to target: URL) {
        runMutation(
            title: String(localized: "Exporting…", bundle: bundle),
            message: String(localized: "Keep Fila open until the export finishes.", bundle: bundle),
            errorTitle: String(localized: "Unable to Export", bundle: bundle),
            useFailureText: true,
        ) { shell in
            let staged = try await shell.stage(path)
            let workspace = staged.deletingLastPathComponent()
            defer { try? FileManager.default.removeItem(at: workspace) }
            let named = workspace.appendingPathComponent(target.lastPathComponent)
            if named != staged { try FileManager.default.moveItem(at: staged, to: named) }
            try await shell.copy(named, into: target.deletingLastPathComponent().path, subtitle: target.path)
        }
    }

    private func save(_ field: MusicLibraryEditor.Field, original: String, value: String) {
        load?.cancel()
        runMutation(
            title: String(localized: "Saving…", bundle: bundle),
            message: String(localized: "Keep Fila open until the library update finishes.", bundle: bundle),
            errorTitle: String(localized: "Unable to Save", bundle: bundle),
        ) { [self] _ in
            applyDetails(try await MusicLibraryEditor.shared.save(id: track.id, field: field, original: original, value: value))
        }
    }

    private func runMutation(
        title: String,
        message: String,
        errorTitle: String,
        useFailureText: Bool = false,
        operation: @escaping @MainActor (any BackendShell) async throws -> Void,
    ) {
        guard !isSaving, let shell = BackendScreens.shell else { return }
        isSaving = true
        navigationItem.rightBarButtonItem?.isEnabled = false
        Task { [self] in
            var failure: Error?
            do {
                try await shell.withProgress(title: title, message: message, cancellable: false, from: self) { _ in
                    try await operation(shell)
                }
            } catch { failure = error }
            isSaving = false
            navigationItem.rightBarButtonItem?.isEnabled = true
            if let failure {
                shell.alert(title: errorTitle, message: useFailureText ? shell.failureText(for: failure) : failure.localizedDescription)
            } else {
                shell.toast(String(localized: "Saved", bundle: bundle))
            }
        }
    }

    // MARK: - Details

    private func reload() {
        load?.cancel()
        load = Task { [weak self, track] in
            do {
                let result = try await MusicLibraryEditor.shared.details(id: track.id)
                guard let self, !Task.isCancelled,
                      details?.values != result.values || details?.editableFields != result.editableFields else { return }
                applyDetails(result)
            } catch {
                guard let self, !Task.isCancelled, details == nil else { return }
                BackendScreens.shell?.alert(title: String(localized: "Unable to Load Song", bundle: bundle), message: error.localizedDescription)
            }
        }
    }

    private func applyDetails(_ result: MusicLibraryEditor.Details) {
        details = result
        let savedTitle = result.values[.title] ?? ""
        title = savedTitle.isEmpty ? String(localized: "Song Details", bundle: bundle) : savedTitle
        reloadDecoration()
        (tableView.cellForRow(at: IndexPath(row: 0, section: 0)) as? MusicTrackPreviewCell)?.show(track, details: result)
        tableView.reloadSections(IndexSet(integer: 1), with: .none)
        tableView.layoutIfNeeded()
    }

    override func numberOfSections(in _: UITableView) -> Int { 2 }

    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 1 : (details == nil ? 0 : MusicLibraryEditor.Field.allCases.count)
    }

    func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 1 && details != nil ? String(localized: "Some details can be edited.", bundle: bundle) : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            let cell = tableView.dequeueReusableCell(withIdentifier: "Preview", for: indexPath) as! MusicTrackPreviewCell
            cell.show(track, details: details)
            return cell
        }
        let field = MusicLibraryEditor.Field.allCases[indexPath.row]
        return tableView.dequeueReusableCell(withIdentifier: "Field", for: indexPath).then {
            $0.contentConfiguration = UIListContentConfiguration.valueCell().with {
                $0.text = fieldTitle(field)
                $0.secondaryText = details?.values[field]
            }
            let editable = details?.editableFields.contains(field) == true
            $0.accessoryType = editable ? .disclosureIndicator : .none
            $0.selectionStyle = editable && !isSaving ? .default : .none
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1, !isSaving, let details else { return }
        let field = MusicLibraryEditor.Field.allCases[indexPath.row]
        guard details.editableFields.contains(field) else { return }
        let original = details.values[field] ?? ""
        let title = fieldTitle(field)
        let alert = UIAlertController(
            title: title,
            message: String(localized: "Edit this song’s details in the device’s music library.", bundle: bundle),
            preferredStyle: .alert,
        )
        alert.addTextField { field in
            field.placeholder = title
            field.text = original
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel", bundle: bundle), style: .cancel))
        let save = UIAlertAction(title: String(localized: "Save", bundle: bundle), style: .default) { [weak self, weak alert] _ in
            let value = alert?.textFields?.first?.text ?? ""
            guard let self, value != original else { return }
            self.save(field, original: original, value: value)
        }
        alert.addAction(save)
        alert.preferredAction = save
        present(alert, animated: true)
    }

    private func fieldTitle(_ field: MusicLibraryEditor.Field) -> String {
        switch field {
        case .title: String(localized: "Title", bundle: bundle)
        case .artist: String(localized: "Artist", bundle: bundle)
        case .album: String(localized: "Album", bundle: bundle)
        case .albumArtist: String(localized: "Album Artist", bundle: bundle)
        case .genre: String(localized: "Genre", bundle: bundle)
        case .composer: String(localized: "Composer", bundle: bundle)
        case .year: String(localized: "Year", bundle: bundle)
        case .trackNumber: String(localized: "Track Number", bundle: bundle)
        case .discNumber: String(localized: "Disc Number", bundle: bundle)
        case .comment: String(localized: "Comment", bundle: bundle)
        }
    }
}
