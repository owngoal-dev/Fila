import FilaBackendKit
import FilaBackendUI
import FilaClient
import FilaLog
import Then
import UIKit

final class GeneralSettingsViewController: UITableViewController {
    private enum Section: Int, CaseIterable { case browsing, fileOperations, scripts, presets }
    private enum BrowsingRow: Int, CaseIterable { case launchLocation, foldersFirst, showsHidden, recordsRecents }

    private let preferences = AppPreferences.shared
    private let session = FileSession.shared
    private var presets = GeneralSettingsViewController.offeredPresets()

    private static func offeredPresets() -> [LocalPreset] {
        let local = FileSession.shared.local
        return local.orderedPresets.filter {
            switch $0 {
            case .applications: BackendComposition.registry.backend(.applications) != nil
            case .music: BackendComposition.registry.backend(.musicLibrary) != nil
            default: local.offersPreset($0)
            }
        }
    }

    init() { super.init(style: .insetGrouped) }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tableView.reloadWithAnimation()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "General")
        navigationItem.backButtonDisplayMode = .minimal
        tableView.do {
            $0.rowHeight = UITableView.automaticDimension
            $0.estimatedRowHeight = FilaUI.minimumTapTarget
            $0.allowsSelection = false
            $0.contentInset.bottom = FilaUI.Spacing.settingsTail
        }
        setEditing(true, animated: false)
    }

    override func numberOfSections(in _: UITableView) -> Int { Section.allCases.count }

    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section) {
        case .browsing: BrowsingRow.allCases.count
        case .presets: presets.count
        default: 1
        }
    }

    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch Section(rawValue: section) {
        case .browsing: String(localized: "Browsing")
        case .fileOperations: String(localized: "File Operations")
        case .scripts: String(localized: "Scripts")
        case .presets: String(localized: "Places")
        case nil: nil
        }
    }

    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch Section(rawValue: section) {
        case .browsing:
            String(localized: "Turning off Remember Recents also deletes the history already recorded.")
        case .fileOperations:
            FileActions.backendHasTrash
                ? String(localized: "Move deleted items to the trash so they can be put back.")
                : String(
                    localized: "There is no trash here: deleting removes items permanently, after you confirm.",
                    comment: "Settings footer under Use Trash when the sandboxed backend has no trash to move items into.",
                )
        case .scripts:
            String(localized: "Fila finds the program a script needs if it isn't in the usual place. Turn this off to run scripts exactly as written.")
        case .presets:
            String(localized: "Drag to reorder. Turn off a place to hide it.")
        case nil: nil
        }
    }

    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        if Section(rawValue: indexPath.section) == .browsing, BrowsingRow(rawValue: indexPath.row) == .launchLocation {
            return launchLocationCell(cell)
        }
        let title: String
        let enabled: Bool
        let update: (Bool) -> Void
        var available = true
        switch Section(rawValue: indexPath.section) {
        case .presets:
            let preset = presets[indexPath.row]
            title = name(of: preset)
            enabled = session.local.isPresetEnabled(preset)
            update = { [session] on in
                do { try session.local.setPreset(preset, enabled: on) }
                catch { FilaLog.error("preset not saved: \(error)") }
            }
            cell.showsReorderControl = true
        case .fileOperations:
            title = String(localized: "Use Trash")
            available = FileActions.backendHasTrash
            enabled = preferences.usesTrash && available
            update = { [preferences] in preferences.usesTrash = $0 }
        case .scripts:
            title = String(localized: "Find Script Interpreters")
            enabled = preferences.redirectsScriptInterpreters
            update = { [preferences] in preferences.redirectsScriptInterpreters = $0 }
        case .browsing where BrowsingRow(rawValue: indexPath.row) == .foldersFirst:
            title = String(localized: "Keep Folders on Top")
            enabled = session.foldersFirst
            update = { [session] in session.setFoldersFirst($0) }
        case .browsing where BrowsingRow(rawValue: indexPath.row) == .recordsRecents:
            title = String(localized: "Remember Recents")
            enabled = preferences.recordsRecents
            update = { [preferences] in preferences.recordsRecents = $0 }
        default:
            title = String(localized: "Show Hidden Files")
            enabled = session.showsHidden
            update = { [session] in session.setShowsHidden($0) }
        }
        var content = cell.defaultContentConfiguration()
        content.text = title
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        let toggle = UISwitch.filaToggle(isOn: enabled, isEnabled: available, label: title) { isOn in
            update(isOn)
            NotificationCenter.default.post(name: .filaPreferencesChanged, object: nil)
        }
        cell.editingAccessoryView = toggle
        cell.accessoryView = toggle
        return cell
    }

    private func launchLocationCell(_ cell: UITableViewCell) -> UITableViewCell {
        let title = String(localized: "Open at Launch")
        var content = cell.defaultContentConfiguration()
        content.text = title
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content

        let selected = preferences.launchLocation
        let button = UIButton(type: .system).then {
            $0.setTitle(Self.name(of: selected), for: .normal)
            $0.titleLabel?.font = .preferredFont(forTextStyle: .body)
            $0.titleLabel?.adjustsFontForContentSizeCategory = true
            $0.accessibilityLabel = title
            $0.accessibilityValue = Self.name(of: selected)
            $0.showsMenuAsPrimaryAction = true
        }
        let choose: (LaunchLocation) -> Void = { [weak self] location in
            self?.preferences.launchLocation = location
            self?.tableView.reloadWithAnimation()
        }
        let fixed: [UIMenuElement] = [LaunchLocation.root, .home, .lastVisited].map { location in
            UIAction(title: Self.name(of: location), state: selected == location ? .on : .off) { _ in choose(location) }
        }
        button.menu = UIMenu(children: FilaMenu.groups(fixed, FilaMenu.collections { choose(.folder($0)) }))
        button.sizeToFit()
        cell.editingAccessoryView = button
        cell.accessoryView = button
        return cell
    }

    private static func name(of location: LaunchLocation) -> String {
        switch location {
        case .root: String(localized: "Root")
        case .home: String(localized: "Home")
        case .lastVisited: String(localized: "Last Visited")
        case let .folder(path):
            if let custom = FileSession.shared.favoriteName(for: path) { return custom }
            return path == "/" ? "/" : (path as NSString).lastPathComponent
        }
    }

    override func tableView(_: UITableView, editingStyleForRowAt _: IndexPath) -> UITableViewCell.EditingStyle { .none }
    override func tableView(_: UITableView, shouldIndentWhileEditingRowAt _: IndexPath) -> Bool { false }
    override func tableView(_: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool { indexPath.section == Section.presets.rawValue }

    override func tableView(_: UITableView, targetIndexPathForMoveFromRowAt source: IndexPath, toProposedIndexPath proposed: IndexPath) -> IndexPath {
        proposed.section == source.section
            ? proposed
            : IndexPath(row: proposed.section < source.section ? 0 : presets.count - 1, section: source.section)
    }

    override func tableView(_: UITableView, moveRowAt source: IndexPath, to destination: IndexPath) {
        presets.insert(presets.remove(at: source.row), at: destination.row)
        var order = session.local.orderedPresets
        var moved = presets.makeIterator()
        for index in order.indices where presets.contains(order[index]) {
            guard let next = moved.next() else { break }
            order[index] = next
        }
        do { try session.local.setPresetOrder(order) }
        catch { FilaLog.error("preset order not saved: \(error)") }
    }

    private func name(of preset: LocalPreset) -> String {
        switch preset {
        case .root:
            FileSession.shared.hello?.backend == .local(reach: .container)
                ? String(localized: "Home")
                : String(localized: "Root")
        case .bootstrap: String(localized: "Bootstrap")
        case .applications: String(localized: "Applications")
        case .mobile: String(localized: "Mobile")
        case .pictures: String(localized: "Pictures")
        case .music: String(localized: "Music")
        case .inbox: String(localized: "Inbox")
        case .trash: String(localized: "Trash")
        }
    }
}
