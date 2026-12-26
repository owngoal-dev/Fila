import CoreImage.CIFilterBuiltins
import FilaBackendUI
import FilaRemote
import SnapKit
import Then
import UIKit

final class FileSharingViewController: UIViewController {
    private enum Section: Int, CaseIterable { case server, credentials, background, connections, qrCode }
    private enum Row: Hashable {
        case status, failure(String), userName, password, port, sharedFolder, keepsRunning
        case connection(UUID), noConnections, clearConnections, qrCode(String)
    }

    private static let visibleConnectionCount = 50
    private static let folderIcon = UIImage(named: "SharingFolder")
    private static let folderIconOff: UIImage? = {
        guard let icon = folderIcon, let input = CIImage(image: icon) else { return nil }
        let filter = CIFilter.photoEffectTonal()
        filter.inputImage = input
        guard let output = filter.outputImage,
              let rendered = CIContext().createCGImage(output, from: input.extent) else { return nil }
        return UIImage(cgImage: rendered, scale: icon.scale, orientation: .up)
    }()

    private let center = FileSharingServer.shared
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Row>!

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "File Sharing")
        view.backgroundColor = .systemGroupedBackground
        collectionView = makeInsetGroupedList(delegate: self, bottomInset: FilaUI.Spacing.settingsTail)
        buildDataSource()
        apply()
        NotificationCenter.default.addObserver(self, selector: #selector(serverChanged), name: .filaRemoteServerChanged, object: nil)
    }

    @objc private func serverChanged() { apply() }

    private func buildDataSource() {
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Row> { [weak self] cell, _, row in
            self?.configure(cell, for: row)
        }
        let qrCell = UICollectionView.CellRegistration<QRCodeCell, Row> { cell, _, row in
            if case let .qrCode(address) = row { cell.show(address) }
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collection, indexPath, row in
            if case .qrCode = row {
                return collection.dequeueConfiguredReusableCell(using: qrCell, for: indexPath, item: row)
            }
            return collection.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: row)
        }
        dataSource.installGroupedHeadersAndFooters(
            header: { section, view in
                var content = UIListContentConfiguration.groupedHeader()
                content.text = section.flatMap(Self.header)
                view.contentConfiguration = content
            },
            footer: { section, view in
                var content = UIListContentConfiguration.groupedFooter()
                content.text = section.flatMap(Self.footer)
                view.contentConfiguration = content
            },
        )
    }

    private func apply() {
        var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        let addresses = center.addresses
        snapshot.appendSections(addresses.isEmpty ? [.server, .credentials, .background, .connections] : Section.allCases)
        snapshot.appendItems([.status] + (center.startFailure.map { [.failure($0)] } ?? []), toSection: .server)
        snapshot.appendItems([.userName, .password, .port, .sharedFolder], toSection: .credentials)
        snapshot.appendItems([.keepsRunning], toSection: .background)
        let entries = center.log.prefix(Self.visibleConnectionCount)
        snapshot.appendItems(
            entries.isEmpty ? [.noConnections] : entries.map { .connection($0.id) } + [.clearConnections],
            toSection: .connections,
        )
        if let first = addresses.first { snapshot.appendItems([.qrCode(first)], toSection: .qrCode) }
        let previous = Set(dataSource.snapshot().itemIdentifiers)
        snapshot.reconfigureItems([.status, .userName, .password, .port, .sharedFolder].filter(previous.contains))
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private var credentialsLocked: Bool { center.isRunning || center.isStarting }

    private var credentialAccessory: UICellAccessory {
        guard credentialsLocked else { return .disclosureIndicator() }
        let lock = UIImageView(image: UIImage(systemName: "lock.fill")).then {
            $0.tintColor = .tertiaryLabel
            $0.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        }
        return .customView(configuration: .init(customView: lock, placement: .trailing()))
    }

    private func configure(_ cell: UICollectionViewListCell, for row: Row) {
        var content = UIListContentConfiguration.valueCell()
        content.textProperties.numberOfLines = 0
        cell.accessories = []
        switch row {
        case .status:
            content = UIListContentConfiguration.subtitleCell()
            content.text = center.isRunning ? String(localized: "Sharing Is On") : String(localized: "Sharing Is Off")
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.textProperties.numberOfLines = 0
            content.secondaryText = center.isRunning
                ? (center.addresses.isEmpty
                    ? String(localized: "No network address. Connect to a local network and try again.")
                    : center.addresses.joined(separator: "\n"))
                : String(localized: "Ready to share with devices on your network.")
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 0
            content.textToSecondaryTextVerticalPadding = FilaUI.Spacing.compact
            content.image = center.isRunning ? Self.folderIcon : Self.folderIconOff
            let hero = CGSize(width: FilaUI.IconSize.hero, height: FilaUI.IconSize.hero)
            content.imageProperties.maximumSize = hero
            content.imageProperties.reservedLayoutSize = hero
            content.imageToTextPadding = FilaUI.Spacing.large
            content.directionalLayoutMargins.top = FilaUI.Spacing.large
            content.directionalLayoutMargins.bottom = FilaUI.Spacing.large
            let toggle = UISwitch.filaToggle(isOn: credentialsLocked, label: String(localized: "File Sharing")) { [weak self] isOn in
                isOn ? self?.center.start() : self?.center.stop()
            }
            cell.accessories = [.customView(configuration: .init(customView: toggle, placement: .trailing()))]
        case let .failure(text):
            content.text = text
            content.textProperties.color = .systemRed
        case .userName:
            content.text = String(localized: "User Name")
            content.secondaryText = AppPreferences.shared.serverUsername
            cell.accessories = [credentialAccessory]
        case .password:
            content.text = String(localized: "Password")
            content.secondaryText = AppPreferences.shared.serverPassword
            content.secondaryTextProperties.font = FilaUI.Font.monospacedValue
            cell.accessories = [credentialAccessory]
        case .port:
            content.text = String(localized: "Port")
            content.secondaryText = String(AppPreferences.shared.serverPort)
            cell.accessories = [credentialAccessory]
        case .sharedFolder:
            content.text = String(localized: "Shared Folder")
            content.secondaryText = AppPreferences.shared.serverRoot
            content.secondaryTextProperties.lineBreakMode = .byTruncatingMiddle
            cell.accessories = [credentialAccessory]
        case .keepsRunning:
            content.text = String(localized: "Keep Sharing in Background")
            let toggle = UISwitch.filaToggle(isOn: AppPreferences.shared.keepsServerRunningInBackground, label: content.text) {
                AppPreferences.shared.keepsServerRunningInBackground = $0
            }
            cell.accessories = [.customView(configuration: .init(customView: toggle, placement: .trailing()))]
        case let .connection(identifier):
            content.text = center.log.first { $0.id == identifier }?.text
            content.textProperties.font = .preferredFont(forTextStyle: .subheadline)
        case .noConnections:
            content.text = String(localized: "No devices have connected yet.")
            content.textProperties.color = .secondaryLabel
        case .clearConnections:
            content.text = String(localized: "Clear History")
            content.textProperties.color = .systemRed
        case .qrCode:
            return
        }
        cell.contentConfiguration = content
    }

    private func edit(_ row: Row) {
        let title: String
        let message: String
        let placeholder: String
        let value: String
        switch row {
        case .userName:
            title = String(localized: "User Name")
            message = String(localized: "Anyone connecting must enter this name.")
            placeholder = String(localized: "User Name")
            value = AppPreferences.shared.serverUsername
        case .password:
            title = String(localized: "Password")
            message = String(localized: "Anyone connecting must enter this password. Leave it empty to generate a new one.")
            placeholder = String(localized: "Password")
            value = AppPreferences.shared.serverPassword
        case .port:
            title = String(localized: "Port")
            message = String(localized: "Enter a port from 1024 to 65535.")
            placeholder = String(localized: "Port")
            value = String(AppPreferences.shared.serverPort)
        default: return
        }
        let alert = UIAlertController.input(
            title: title,
            message: message,
            placeholder: placeholder,
            text: value,
            confirmTitle: String(localized: "Save"),
        ) { [weak self] text in
            switch row {
            case .userName: AppPreferences.shared.serverUsername = text
            case .password: AppPreferences.shared.serverPassword = text
            case .port:
                guard let port = UInt16(text), port >= 1024 else {
                    self?.presentMessage(String(localized: "Invalid Port"), message: String(localized: "Enter a port from 1024 to 65535."))
                    return
                }
                AppPreferences.shared.serverPort = port
            default: return
            }
            self?.apply()
        }
        present(alert, animated: true)
    }

    private func chooseSharedFolder() {
        let picker = SaveDestinationViewController(
            message: String(localized: "Devices on the network see only what is inside this folder."),
            link: FileSession.shared.link,
        ) { [weak self] url in
            AppPreferences.shared.serverRoot = url.path
            self?.apply()
        }
        presentAsSheet(UINavigationController(rootViewController: picker))
    }

    private static func header(for section: Section) -> String? {
        switch section {
        case .server: nil
        case .credentials: String(localized: "Connection Settings")
        case .background: String(localized: "Background Sharing")
        case .connections: String(localized: "Connections")
        case .qrCode: String(localized: "Scan to Connect")
        }
    }

    private static func footer(for section: Section) -> String? {
        switch section {
        case .server:
            String(localized: "Open an address in a web browser on the same network. Anyone with the password can reach everything inside the shared folder. The connection is not encrypted, so use it only on a network you trust.")
        case .credentials: String(localized: "Changes take effect the next time you start sharing.")
        case .background:
            String(localized: "iOS allows only a short time to finish transfers after you leave Fila. Sharing then stops and connected devices disconnect.")
        case .connections: nil
        case .qrCode: String(localized: "Point another device's camera at the code to open Fila in its browser.")
        }
    }
}

extension FileSharingViewController: UICollectionViewDelegate {
    func collectionView(_: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .userName, .password, .port, .sharedFolder: !credentialsLocked
        case .clearConnections: true
        default: false
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case let row? where row == .userName || row == .password || row == .port: edit(row)
        case .sharedFolder: chooseSharedFolder()
        case .clearConnections: center.clearLog()
        default: break
        }
    }
}

private final class QRCodeCell: UICollectionViewListCell {
    private static let side: CGFloat = 200
    private var address: String?

    private let imageView = UIImageView().then {
        $0.contentMode = .scaleAspectFit
        $0.layer.magnificationFilter = .nearest
        $0.backgroundColor = .white
        $0.layer.cornerRadius = FilaUI.Spacing.small
        $0.layer.masksToBounds = true
    }

    private let label = UILabel().then {
        $0.font = FilaUI.Font.monospacedFootnote
        $0.textColor = .secondaryLabel
        $0.textAlignment = .center
        $0.adjustsFontForContentSizeCategory = true
        $0.numberOfLines = 0
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(imageView)
        contentView.addSubview(label)
        imageView.snp.makeConstraints {
            $0.top.equalToSuperview().offset(FilaUI.Spacing.large)
            $0.centerX.equalToSuperview()
            $0.size.equalTo(Self.side)
        }
        label.snp.makeConstraints {
            $0.top.equalTo(imageView.snp.bottom).offset(FilaUI.Spacing.medium)
            $0.leading.trailing.bottom.equalToSuperview().inset(FilaUI.Spacing.large)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    func show(_ address: String) {
        label.text = address
        self.address = address
        drawCode()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.displayScale != traitCollection.displayScale { drawCode() }
    }

    private func drawCode() {
        let scale = traitCollection.displayScale
        guard let address, scale > 0 else { return }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(address.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { imageView.image = nil; return }
        let padded = output.extent.insetBy(dx: -4, dy: -4) // Quiet zone required by scanners.
        let transform = CGAffineTransform(scaleX: Self.side * scale / padded.width, y: Self.side * scale / padded.height)
        let scaled = output.samplingNearest().transformed(by: transform)
        imageView.image = CIContext().createCGImage(scaled, from: padded.applying(transform))
            .map { UIImage(cgImage: $0, scale: scale, orientation: .up) }
    }
}
