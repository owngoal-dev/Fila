import AlertController
import FilaBackendUI
import FilaClient
import FilaProtocol
import SnapKit
import Then
import UIKit

final class CompressViewController: UIViewController {
    struct Choice {
        var name: String
        var directory: String
        var options: ArchiveOptions
    }

    private enum Section: Int, CaseIterable { case name, options, destination }
    private enum Row: Hashable { case name, format, level, password, encryption, destination }

    private var name: String
    private var directory: String
    private let link: any LocalFileAccess
    private var format: ArchiveFormat = .zip
    private var level: ZipCompression = .balanced
    private var encryption: ZipEncryption = .aes256
    private var password = ""
    private let confirm: (Choice) -> Void

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Row>!

    init(suggestedName: String, directory: String, link: any LocalFileAccess, confirm: @escaping (Choice) -> Void) {
        name = suggestedName
        self.directory = directory
        self.link = link
        self.confirm = confirm
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Compress")
        navigationItem.leftBarButtonItem = UIBarButtonItem.icon(systemName: "xmark", label: String(localized: "Cancel")) { [weak self] in
            self?.dismiss(animated: true)
        }
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Compress"), style: .done, target: self, action: #selector(commit),
        )
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        let configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped).with {
            $0.headerMode = .supplementary
            $0.footerMode = .supplementary
        }
        collectionView = UICollectionView(
            frame: .zero,
            collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration),
        ).then {
            $0.keyboardDismissMode = .onDrag
            $0.delegate = self
        }
        view.addSubview(collectionView)
        collectionView.snp.makeConstraints { $0.edges.equalToSuperview() }
        buildDataSource()
        apply()
    }

    private func buildDataSource() {
        let field = UICollectionView.CellRegistration<TextFieldCell, Row> { [weak self] cell, _, _ in
            guard let self else { return }
            cell.configure(text: name, placeholder: String(localized: "Archive name"), suffix: "." + format.filenameExtension) {
                self.name = $0
            }
        }
        let choice = UICollectionView.CellRegistration<UICollectionViewListCell, Row> { [weak self] cell, _, row in
            guard let self else { return }
            var content = UIListContentConfiguration.valueCell()
            cell.accessories = []
            switch row {
            case .format:
                content.text = String(localized: "Format")
                cell.accessories = [menuAccessory(ArchiveFormat.allCases, selected: format, title: Self.title(for:), label: content.text) { self.format = $0 }]
            case .level:
                content.text = String(localized: "Compression")
                cell.accessories = [menuAccessory(ZipCompression.allCases, selected: level, title: Self.title(for:), label: content.text) { self.level = $0 }]
            case .encryption:
                content.text = String(localized: "Encryption")
                cell.accessories = [menuAccessory(ZipEncryption.allCases, selected: encryption, title: Self.title(for:), label: content.text) { self.encryption = $0 }]
            case .password:
                content.text = String(localized: "Password")
                content.secondaryText = password.isEmpty ? String(localized: "None") : String(repeating: "•", count: 8)
                cell.accessories = [.disclosureIndicator()]
            case .destination:
                content.text = String(localized: "Save To")
                content.secondaryText = directory
                content.secondaryTextProperties.lineBreakMode = .byTruncatingMiddle
                cell.accessories = [.disclosureIndicator()]
            case .name: return
            }
            cell.contentConfiguration = content
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader,
        ) { view, _, indexPath in
            var content = UIListContentConfiguration.groupedHeader()
            content.text = Section(rawValue: indexPath.section) == .options ? String(localized: "Options") : nil
            view.contentConfiguration = content
        }
        let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter,
        ) { [weak self] view, _, indexPath in
            var content = UIListContentConfiguration.groupedFooter()
            content.text = self?.footerText(for: indexPath.section)
            view.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collection, indexPath, row in
            row == .name
                ? collection.dequeueConfiguredReusableCell(using: field, for: indexPath, item: row)
                : collection.dequeueConfiguredReusableCell(using: choice, for: indexPath, item: row)
        }
        dataSource.supplementaryViewProvider = { collection, kind, indexPath in
            kind == UICollectionView.elementKindSectionHeader
                ? collection.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
                : collection.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
        }
    }

    private func menuAccessory<Value: Equatable>(
        _ values: [Value], selected: Value, title: @escaping (Value) -> String, label: String?, choose: @escaping (Value) -> Void,
    ) -> UICellAccessory {
        let button = UIButton(configuration: .plain()).then {
            $0.menu = UIMenu(children: values.map { value in
                UIAction(title: title(value), state: value == selected ? .on : .off) { [weak self] _ in
                    choose(value)
                    self?.apply()
                }
            })
            $0.showsMenuAsPrimaryAction = true
            $0.changesSelectionAsPrimaryAction = true
            $0.configuration?.baseForegroundColor = .secondaryLabel
            $0.accessibilityLabel = label
            $0.accessibilityValue = title(selected)
        }
        return .customView(configuration: .init(customView: button, placement: .trailing()))
    }

    private func footerText(for section: Int) -> String? {
        switch Section(rawValue: section) {
        case .options where format != .zip:
            String(localized: "Only ZIP archives can be protected with a password.")
        case .options where !password.isEmpty:
            encryption == .aes256
                ? String(localized: "AES-256 provides strong encryption, but some older tools cannot open these archives.")
                : String(localized: "ZipCrypto offers broad compatibility but weak password protection.")
        case .destination:
            String(localized: "The archive will be created in this folder.")
        default: nil
        }
    }

    private func apply() {
        var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        snapshot.appendSections(Section.allCases)
        snapshot.appendItems([.name], toSection: .name)
        var options: [Row] = [.format]
        if format == .zip { options += password.isEmpty ? [.level, .password] : [.level, .password, .encryption] }
        snapshot.appendItems(options, toSection: .options)
        snapshot.appendItems([.destination], toSection: .destination)
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: dataSource.snapshot().numberOfItems > 0)
        for view in collectionView.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
            guard let cell = view as? UICollectionViewListCell,
                  var content = cell.contentConfiguration as? UIListContentConfiguration,
                  let section = collectionView.indexPath(forSupplementaryView: view)?.section else { continue }
            content.text = footerText(for: section)
            cell.contentConfiguration = content
        }
    }

    private func promptPassword() {
        let first = AlertInputViewController(
            title: String.LocalizationValue("Set Password"),
            message: String.LocalizationValue("Enter a password for the archive. Leave it empty for no password."),
            placeholder: String.LocalizationValue("Password"),
            text: "",
            doneButtonText: String.LocalizationValue("Next"),
        ) { [weak self] entered in
            guard let self else { return }
            guard !entered.isEmpty else {
                password = ""
                apply()
                return
            }
            let second = AlertInputViewController(
                title: String.LocalizationValue("Confirm Password"),
                message: String.LocalizationValue("Enter the password again."),
                placeholder: String.LocalizationValue("Password"),
                text: "",
                doneButtonText: String.LocalizationValue("Set"),
            ) { [weak self] confirmed in
                guard let self else { return }
                guard confirmed == entered else {
                    presentMessage(
                        String(localized: "Passwords Do Not Match"),
                        message: String(localized: "The password was not changed. Try again."),
                    )
                    return
                }
                password = confirmed
                apply()
            }.typingLiterally()
            present(second, animated: true)
        }.typingLiterally()
        present(first, animated: true)
    }

    private func promptDestination() {
        let picker = SaveDestinationViewController(link: link) { [weak self] url in
            self?.directory = url.path
            self?.apply()
        }
        presentAsSheet(UINavigationController(rootViewController: picker))
    }

    @objc private func commit() {
        view.endEditing(true)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FilaGuard.isComponent(trimmed) else {
            FeedbackAlert.show(
                String(localized: "Invalid Name"),
                message: String(localized: "Enter an archive name without slashes. “.” and “..” cannot be used."),
            )
            return
        }
        let choice = Choice(
            name: trimmed + "." + format.filenameExtension,
            directory: directory,
            options: ArchiveOptions(
                format: format,
                zipCompression: level,
                encryption: encryption,
                password: format == .zip && !password.isEmpty ? password : nil,
            ),
        )
        dismiss(animated: true) { self.confirm(choice) }
    }

    private static func title(for format: ArchiveFormat) -> String {
        switch format {
        case .zip: "ZIP"
        case .tarZstd: "TAR + Zstandard"
        case .tar: "TAR"
        case .tarGzip: "TAR + Gzip"
        case .tarBzip2: "TAR + Bzip2"
        case .tarXz: "TAR + XZ"
        case .tarLzma: "TAR + LZMA"
        case .tarLzip: "TAR + Lzip"
        case .tarLz4: "TAR + LZ4"
        }
    }

    private static func title(for level: ZipCompression) -> String {
        switch level {
        case .balanced: String(localized: "Balanced")
        case .smallest: String(localized: "Smallest")
        case .store: String(localized: "Uncompressed")
        }
    }

    private static func title(for encryption: ZipEncryption) -> String {
        switch encryption {
        case .aes256: "AES-256"
        case .zipCrypto: "ZipCrypto"
        }
    }
}

extension CompressViewController: UICollectionViewDelegate {
    func collectionView(_: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        dataSource.itemIdentifier(for: indexPath) == .password || dataSource.itemIdentifier(for: indexPath) == .destination
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        view.endEditing(true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case .password: promptPassword()
        case .destination: promptDestination()
        default: break
        }
    }
}

private final class TextFieldCell: UICollectionViewListCell {
    private let field = UITextField()
    private let suffixLabel = UILabel()
    private var leadingInset: Constraint?
    private var trailingInset: Constraint?
    private var onChange: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        field.do {
            $0.font = .preferredFont(forTextStyle: .body)
            $0.adjustsFontForContentSizeCategory = true
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
            $0.smartQuotesType = .no
            $0.smartDashesType = .no
            $0.clearButtonMode = .whileEditing
            $0.returnKeyType = .done
            $0.addTarget(self, action: #selector(changed), for: .editingChanged)
            $0.addTarget(self, action: #selector(finishTextEntry(_:)), for: .editingDidEndOnExit)
        }
        suffixLabel.do {
            $0.font = .preferredFont(forTextStyle: .body)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let row = UIStackView(arrangedSubviews: [field, suffixLabel]).then {
            $0.alignment = .center
            $0.spacing = FilaUI.Spacing.compact
        }
        contentView.addSubview(row)
        row.snp.makeConstraints {
            leadingInset = $0.leading.equalTo(contentView.safeAreaLayoutGuide).offset(FilaUI.Spacing.large).constraint
            trailingInset = $0.trailing.equalTo(contentView.safeAreaLayoutGuide).offset(-FilaUI.Spacing.large).constraint
            $0.top.bottom.equalToSuperview().inset(FilaUI.Spacing.small)
            $0.height.greaterThanOrEqualTo(FilaUI.minimumTapTarget - 2 * FilaUI.Spacing.small)
        }
    }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        let inset = listContentHorizontalInset()
        leadingInset?.update(offset: inset)
        trailingInset?.update(offset: -inset)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    func configure(text: String, placeholder: String, suffix: String, onChange: @escaping (String) -> Void) {
        field.text = text
        field.placeholder = placeholder
        field.accessibilityLabel = placeholder
        suffixLabel.text = suffix
        self.onChange = onChange
    }

    @objc private func changed() { onChange?(field.text ?? "") }
    @objc private func finishTextEntry(_ sender: UITextField) { sender.resignFirstResponder() }
}
