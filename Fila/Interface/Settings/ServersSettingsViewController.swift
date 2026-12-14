import AlertController
import FilaBackendKit
import FilaBackendUI
import Then
import UIKit

final class ServersSettingsViewController: UITableViewController {
    private enum Row { case server(BackendID), add }

    private var setups: [BackendConnectionSetup] { BackendComposition.registry.connectionSetups }
    private var updates: Task<Void, Never>?

    init() {
        super.init(style: .insetGrouped)
        title = String(localized: "Servers")
        navigationItem.backButtonDisplayMode = .minimal
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    deinit { updates?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        updates = Task { [weak self] in
            for await _ in BackendComposition.sidebar.updates() {
                guard let self, !Task.isCancelled else { return }
                tableView.reloadData()
            }
        }
    }

    private func rows(for setup: BackendConnectionSetup) -> [Row] {
        BackendComposition.registry.backends.filter { setup.owns($0.id) }.map { .server($0.id) } + [.add]
    }

    override func numberOfSections(in _: UITableView) -> Int { setups.count }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int { rows(for: setups[section]).count }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? { setups[section].listTitle }

    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == setups.count - 1 else { return nil }
        return String(localized: "Saved servers are listed under Servers in the sidebar. Removing one forgets its saved password and favorites; nothing on the server is changed.")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let setup = setups[indexPath.section]
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        switch rows(for: setup)[indexPath.row] {
        case let .server(id):
            var content = UIListContentConfiguration.subtitleCell()
            let root = BackendComposition.registry.backend(id)?.root
            content.text = root?.displayName
            content.secondaryText = root?.detail
            content.textProperties.numberOfLines = 2
            content.textProperties.lineBreakMode = .byTruncatingMiddle
            content.secondaryTextProperties.numberOfLines = 2
            content.secondaryTextProperties.lineBreakMode = .byTruncatingMiddle
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
            content.image = root.flatMap(SidebarLocation.image(for:))
            let iconSize = CGSize(width: FilaUI.IconSize.file, height: FilaUI.IconSize.file)
            content.imageProperties.maximumSize = iconSize
            content.imageProperties.reservedLayoutSize = iconSize
            cell.contentConfiguration = content
            cell.accessoryType = .disclosureIndicator
        case .add:
            var content = UIListContentConfiguration.cell()
            content.text = String(localized: "Add \(setup.title)…")
            content.textProperties.color = .tintColor
            cell.contentConfiguration = content
            cell.accessoryType = .none
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let setup = setups[indexPath.section]
        let id: BackendID? = if case let .server(id) = rows(for: setup)[indexPath.row] { id } else { nil }
        if let screen = setup.makeScreen(id) as? UIViewController { presentAsSheet(screen) }
    }

    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let setup = setups[indexPath.section]
        guard case let .server(id) = rows(for: setup)[indexPath.row] else { return nil }
        let remove = UIContextualAction(style: .destructive, title: String(localized: "Remove")) { [weak self] _, _, done in
            done(false)
            self?.confirmRemoval(of: id, through: setup)
        }
        return UISwipeActionsConfiguration(actions: [remove])
    }

    private func confirmRemoval(of id: BackendID, through setup: BackendConnectionSetup) {
        guard let name = BackendComposition.registry.backend(id)?.root.displayName else { return }
        let alert = AlertViewController(
            title: String.LocalizationValue("Remove “\(name)”?"),
            message: String.LocalizationValue("Its saved password and favorites are forgotten. Nothing on the server is changed."),
        ) { context in
            context.addAction(title: String.LocalizationValue("Cancel")) { context.dispose() }
            context.addAction(title: String.LocalizationValue("Remove"), attribute: .accent) {
                context.dispose {
                    do { try setup.remove(id) }
                    catch { FeedbackAlert.show(String(localized: "Unable to Remove Server"), message: FailureMessage.text(for: error)) }
                }
            }
        }
        present(alert, animated: true)
    }
}
