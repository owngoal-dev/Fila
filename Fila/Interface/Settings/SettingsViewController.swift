import FilaBackendUI
import FilaClient
import FilaProtocol
import SnapKit
import Then
import UIKit

final class SettingsViewController: UIViewController {
    private enum Page { case main, about }
    private enum Section: Hashable { case groups, operations, connectivity, branding, about, backends }
    private enum Row: Hashable {
        case general, sharing, servers, about, tasks, log, version, daemon, protocolVersion, installRoot, license
        case backend(String)
    }

    private let page: Page
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Row>!
    private var hello: LocalHello?

    convenience init() { self.init(page: .main) }

    private init(page: Page) {
        self.page = page
        super.init(nibName: nil, bundle: nil)
        navigationItem.backButtonDisplayMode = .minimal
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = page == .main ? String(localized: "Settings") : String(localized: "Details")
        view.backgroundColor = .systemGroupedBackground
        collectionView = makeInsetGroupedList(delegate: self, bottomInset: page == .main ? 0 : FilaUI.Spacing.settingsTail)
        buildDataSource()
        apply()
        if page == .about {
            Task { [weak self] in
                self?.hello = await FileSession.shared.ready()
                self?.apply()
            }
        }
    }

    private func buildDataSource() {
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Row> { [weak self] cell, _, row in
            self?.configure(cell, for: row)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collection, indexPath, row in
            collection.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: row)
        }
        dataSource.installGroupedHeadersAndFooters(
            header: { section, view in
                var content = UIListContentConfiguration.groupedHeader()
                content.text = section.flatMap(Self.header)
                view.contentConfiguration = content
            },
            footer: { [weak self] section, view in
                var content = UIListContentConfiguration.groupedFooter()
                content.text = section.flatMap { self?.footer(for: $0) }
                if section == .branding {
                    content.text = "OwnGoal Studio × AI"
                    content.textProperties.alignment = .center
                    content.textProperties.color = .tertiaryLabel
                    content.directionalLayoutMargins.top = FilaUI.Spacing.settingsTail
                    content.directionalLayoutMargins.bottom = FilaUI.Spacing.settingsTail
                }
                view.contentConfiguration = content
            },
        )
    }

    private func apply() {
        var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        switch page {
        case .main:
            snapshot.appendSections([.groups, .operations, .connectivity, .about, .branding])
            let servers: [Row] = BackendComposition.registry.connectionSetups.isEmpty ? [] : [.servers]
            snapshot.appendItems([.general], toSection: .groups)
            snapshot.appendItems([.tasks, .log], toSection: .operations)
            snapshot.appendItems([.sharing] + servers, toSection: .connectivity)
            snapshot.appendItems([.version, .about, .license], toSection: .about)
        case .about:
            snapshot.appendSections([.about, .backends])
            snapshot.appendItems([.daemon, .protocolVersion, .installRoot], toSection: .about)
            snapshot.appendItems(BackendComposition.registry.modules.map { .backend($0.bundleIdentifier) }, toSection: .backends)
        }
        dataSource.applySnapshotUsingReloadData(snapshot)
    }

    private var privileged: LocalHello? { hello?.isPrivileged == true ? hello : nil }

    private var daemonState: String {
        switch hello?.backend {
        case .none: String(localized: "Connecting…")
        case .daemon: String(localized: "Connected")
        case .local(.container): String(localized: "Sandboxed")
        case .local(.user): String(localized: "Not Running")
        }
    }

    private func configure(_ cell: UICollectionViewListCell, for row: Row) {
        switch row {
        case .general: configureDisclosure(cell, title: String(localized: "General"))
        case .sharing: configureDisclosure(cell, title: String(localized: "File Sharing"))
        case .tasks: configureDisclosure(cell, title: String(localized: "Tasks"))
        case .servers: configureDisclosure(cell, title: String(localized: "Servers"))
        case .about: configureDisclosure(cell, title: String(localized: "Details"))
        case .log: configureDisclosure(cell, title: String(localized: "Log"))
        case .license: configureDisclosure(cell, title: String(localized: "Open Source Licenses"))
        case .version: configureFact(cell, title: String(localized: "Version"), value: Self.version(of: .main))
        case .daemon: configureFact(cell, title: String(localized: "Daemon"), value: daemonState)
        case .protocolVersion:
            configureFact(cell, title: String(localized: "Protocol Version"), value: privileged.map { String($0.protocolVersion) } ?? "—")
        case .installRoot:
            configureFact(cell, title: String(localized: "Install Root"), value: privileged.map { $0.installRoot.isEmpty ? "/" : $0.installRoot } ?? "—")
        case let .backend(identifier):
            let module = BackendComposition.registry.modules.first { $0.bundleIdentifier == identifier }
            configureFact(cell, title: module?.frameworkName ?? identifier, value: Self.version(of: Bundle(identifier: identifier)))
        }
    }

    private func configureDisclosure(_ cell: UICollectionViewListCell, title: String) {
        var content = UIListContentConfiguration.cell()
        content.text = title
        cell.contentConfiguration = content
        cell.accessories = [.disclosureIndicator()]
    }

    private func configureFact(_ cell: UICollectionViewListCell, title: String, value: String) {
        var content = UIListContentConfiguration.valueCell()
        content.text = title
        content.secondaryText = value
        content.secondaryTextProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.accessories = []
    }

    private static func header(for section: Section) -> String? {
        switch section {
        case .groups, .branding: nil
        case .operations: String(localized: "Operations")
        case .connectivity: String(localized: "Connectivity")
        case .backends: String(localized: "Backends")
        case .about: String(localized: "About")
        }
    }

    private func footer(for section: Section) -> String? {
        guard section == .about else { return nil }
        return switch hello?.backend {
        case .none, .daemon: nil
        case .local(.user):
            String(localized: "Fila is running without root access. It can read most of the device, but it can only change files that belong to it. Install the Fila .deb on a supported device for full access.")
        case .local(.container):
            String(localized: "Fila is running without root access. iOS limits it to its own files and the files you open in it. Install the Fila .deb on a supported device for full access.")
        }
    }

    private static func version(of bundle: Bundle?) -> String {
        guard let info = bundle?.infoDictionary else { return "—" }
        return "\(info["CFBundleShortVersionString"] as? String ?? "—") (\(info["CFBundleVersion"] as? String ?? "—"))"
    }
}

extension SettingsViewController: UICollectionViewDelegate {
    func collectionView(_: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        [.general, .sharing, .servers, .about, .license, .log, .tasks].contains(dataSource.itemIdentifier(for: indexPath))
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case .general: navigationController?.pushViewController(GeneralSettingsViewController(), animated: true)
        case .sharing: navigationController?.pushViewController(FileSharingViewController(), animated: true)
        case .tasks: navigationController?.pushViewController(TransfersViewController(), animated: true)
        case .license: navigationController?.pushViewController(LicensesViewController(), animated: true)
        case .servers: navigationController?.pushViewController(ServersSettingsViewController(), animated: true)
        case .about: navigationController?.pushViewController(SettingsViewController(page: .about), animated: true)
        case .log:
            Task { [weak self] in
                let log = LogViewController()
                await log.loadEverything()
                guard let self, let navigation = navigationController, navigation.topViewController === self else { return }
                navigation.pushViewController(log, animated: true)
            }
        default: break
        }
    }
}

extension UIViewController {
    func presentSettings() {
        let settings = SettingsViewController()
        let navigation = UINavigationController(rootViewController: settings)
        let close = UIBarButtonItem(
            image: UIImage(systemName: "checkmark"),
            primaryAction: UIAction { [weak navigation] _ in navigation?.dismiss(animated: true) },
        )
        close.accessibilityLabel = String(localized: "Close")
        settings.navigationItem.rightBarButtonItem = close
        if (presentedViewController as? UINavigationController)?.viewControllers.first is SidebarViewController {
            dismiss(animated: true) { [weak self] in self?.presentAsSheet(navigation) }
        } else {
            presentAsSheet(navigation)
        }
    }
}
