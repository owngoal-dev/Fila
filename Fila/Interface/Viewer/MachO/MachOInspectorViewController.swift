import FilaBackendUI
import FilaClient
import FilaFormats
import FilaProtocol
import SnapKit
import Then
import UIKit

final class MachOInspectorViewController: TabContentViewController {
    private enum Row {
        case fact(String, String)
        case entitlements(PropertyListValue)
        case list(String, [String])

        var label: String {
            switch self {
            case let .fact(label, _), let .list(label, _): label
            case .entitlements: String(localized: "Entitlements")
            }
        }
    }

    private struct Item: Hashable {
        let slice: Int
        let label: String
    }

    private let file: DescriptorFile
    private let table = UITableView(frame: .zero, style: .insetGrouped)
    private var readingTask: Task<Void, Never>?
    private var dataSource: TitledTableDataSource<Int, Item>!
    private var names: [String] = []
    private var rows: [Item: Row] = [:]

    init(details: FileDetails, file: DescriptorFile, link _: any LocalFileAccess) {
        self.file = file
        super.init(nibName: nil, bundle: nil)
        title = URL(fileURLWithPath: details.path).lastPathComponent
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { readingTask?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        table.do {
            $0.delegate = self
            $0.backgroundView = StatusView(content: .loading(String(localized: "Loading…")))
        }
        buildDataSource()
        view.addSubview(table)
        table.snp.makeConstraints {
            $0.top.bottom.equalToSuperview()
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    private func reload() {
        readingTask?.cancel()
        do {
            let descriptor = try file.duplicate()
            readingTask = Task { [weak self] in
                let worker = Task.detached(priority: .userInitiated) {
                    defer { close(descriptor) }
                    let image = try FilaFormats.MachOImage(descriptor: descriptor)
                    return try image.slices.map { slice in
                        try Task.checkCancellation()
                        return try (slice, image.inspect(slice), Result { try image.entitlements(of: slice)?.root })
                    }
                }
                do {
                    let architectures = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                    guard !Task.isCancelled, let self else { return }
                    var updatedRows: [Item: Row] = [:]
                    var updatedNames: [String] = []
                    var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
                    for (index, architecture) in architectures.enumerated() {
                        let built = Self.rows(
                            for: architecture.0,
                            inspection: architecture.1,
                            entitlements: architecture.2.map { $0.map(Self.displayValue) },
                            isUniversal: architectures.count > 1,
                        )
                        let items = built.map { Item(slice: index, label: $0.label) }
                        for (item, row) in zip(items, built) { updatedRows[item] = row }
                        updatedNames.append(architecture.0.architecture)
                        snapshot.appendSections([index])
                        snapshot.appendItems(items, toSection: index)
                    }
                    rows = updatedRows
                    names = updatedNames
                    table.backgroundView = nil
                    let existing = Set(dataSource.snapshot().itemIdentifiers)
                    snapshot.reconfigureItems(snapshot.itemIdentifiers.filter(existing.contains))
                    dataSource.apply(snapshot, animatingDifferences: true, completion: nil)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.showFailure(error)
                }
            }
        } catch { showFailure(error) }
    }

    private func showFailure(_ error: Error) {
        guard rows.isEmpty else { return }
        table.backgroundView = StatusView(content: .message(
            symbol: "exclamationmark.triangle",
            title: String(localized: "Unable to Read This File"),
            detail: FailureMessage.text(for: error),
        ))
    }

    private func buildDataSource() {
        table.register(UITableViewCell.self, forCellReuseIdentifier: "Row")
        dataSource = TitledTableDataSource(tableView: table) { [weak self] table, indexPath, item in
            let cell = table.dequeueReusableCell(withIdentifier: "Row", for: indexPath)
            var content = UIListContentConfiguration.valueCell()
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .body)
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 0
            content.text = item.label
            switch self?.rows[item] {
            case let .fact(_, value):
                content.secondaryText = value
                cell.accessoryType = .none
                cell.selectionStyle = .none
            case let .entitlements(value):
                content.secondaryText = String(format: String(localized: "%lld keys"), Int64(value.childCount))
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = .default
            case let .list(_, items):
                content.secondaryText = String(format: String(localized: "%lld items"), Int64(items.count))
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = .default
            case nil:
                break
            }
            cell.contentConfiguration = content
            return cell
        }
        dataSource.header = { [weak self] slice in self?.names[slice] }
    }

    private static func rows(
        for architecture: FilaFormats.MachOImage.Slice,
        inspection: FilaFormats.MachOImage.Inspection,
        entitlements: Result<PropertyListValue?, Error>,
        isUniversal: Bool,
    ) -> [Row] {
        let entitlementsRow: Row = switch entitlements {
        case let .success(value?): .entitlements(value)
        case .success(nil): .fact(String(localized: "Entitlements"), String(localized: "None"))
        case .failure:
            .fact(
                String(localized: "Entitlements"),
                String(
                    localized: "Unreadable",
                    comment: "The value of a binary's Entitlements row when its signature carries entitlements Fila cannot read.",
                ),
            )
        }
        let encryption = if let method = inspection.encryptionMethod, method != 0 {
            String(
                format: String(localized: "Encrypted, method %u, %@ region"),
                method,
                FilePresentation.byteLabel(Int64(inspection.encryptedByteCount ?? 0)),
            )
        } else {
            String(localized: "Not encrypted")
        }
        let details: [(String, String?)] = [
            (String(localized: "Slice Size"), isUniversal ? FilePresentation.byteLabel(architecture.byteCount) : nil),
            (String(localized: "Install Name"), architecture.installName),
            (String(localized: "Platform"), inspection.platform),
            (String(localized: "Minimum OS"), inspection.minimumOS),
            (String(localized: "SDK"), inspection.sdk),
            (String(localized: "Source Version"), inspection.sourceVersion),
            (String(localized: "Entry Offset"), inspection.entryOffset.map { String(format: "0x%llX", $0) }),
            (String(localized: "Symbols"), inspection.symbolCount.map(String.init)),
            (String(localized: "UUID"), architecture.uuid?.uuidString),
            (String(localized: "Flags"), inspection.flags.isEmpty ? nil : inspection.flags.joined(separator: ", ")),
            (String(localized: "Encryption"), encryption),
            (String(localized: "Signing Identifier"), inspection.signingIdentifier),
            (String(localized: "Team Identifier"), inspection.teamIdentifier),
        ]
        return [
            .fact(String(localized: "Type"), fileType(architecture.fileType)),
            .fact(String(localized: "Signature"), architecture.isCodeSigned
                ? (inspection.isAdHoc == true ? String(localized: "Ad hoc") : String(localized: "Signed"))
                : String(localized: "None")),
            .list(String(localized: "Linked Libraries"), architecture.linkedLibraries),
            entitlementsRow,
            .list(String(localized: "Runpaths"), inspection.runpaths),
            .list(String(localized: "Load Commands"), inspection.loadCommands),
            .list(String(localized: "Segments"), inspection.segments.map { segment in
                [
                    segment.name + " · " + segment.protections,
                    String(localized: "Virtual Address") + ": " + String(format: "0x%llX", segment.virtualAddress)
                        + " · " + FilePresentation.byteLabel(Int64(clamping: segment.virtualSize)),
                    String(localized: "File Offset") + ": " + String(format: "0x%llX", segment.fileOffset)
                        + " · " + FilePresentation.byteLabel(Int64(clamping: segment.fileSize)),
                    String(localized: "Sections") + ": " + segment.sections.joined(separator: ", "),
                ].joined(separator: "\n")
            }),
            .list(String(localized: "Details"), details.compactMap { label, value in value.map { "\(label): \($0)" } }),
        ]
    }

    private static func displayValue(_ value: FilaFormats.PropertyListValue) -> PropertyListValue {
        switch value {
        case let .boolean(v): .boolean(v)
        case let .integer(v): .integer(v)
        case let .real(v): .real(v)
        case let .string(v): .string(v)
        case let .date(v): .date(v)
        case let .data(v): .data(v)
        case let .array(v): .array(v.map(displayValue))
        case let .dictionary(v): .dictionary(v.keys.sorted().map { (key: $0, value: displayValue(v[$0]!)) })
        case let .unrepresentable(text): .readOnly(text)
        }
    }

    private static func fileType(_ value: FilaFormats.MachOImage.FileType?) -> String {
        switch value {
        case .object: String(localized: "Object File")
        case .executable: String(localized: "Executable")
        case .core: String(localized: "Core Dump")
        case .dynamicLibrary: String(localized: "Dynamic Library")
        case .dynamicLinker: String(localized: "Dynamic Linker")
        case .bundle: String(localized: "Bundle")
        case .dynamicLibraryStub: String(localized: "Library Stub")
        case .debugSymbols: String(localized: "Debug Symbols")
        case .kernelExtension: String(localized: "Kernel Extension")
        case .fileSet: String(localized: "File Set")
        case .fixedVMLibrary: String(localized: "Fixed VM Library")
        case .preload: String(localized: "Preload File")
        case nil: String(localized: "Unknown")
        }
    }
}

extension MachOInspectorViewController: UITableViewDelegate {
    func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let item = dataSource.itemIdentifier(for: indexPath),
              case let .fact(_, value) = rows[item] else { return nil }
        return copyContextMenu(value)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        switch rows[item] {
        case .fact, nil: break
        case let .entitlements(value):
            pushDetail(PropertyListEditorViewController(title: String(localized: "Entitlements"), value: value))
        case let .list(label, items):
            pushDetail(KeyValueListViewController(title: label, rows: items.map { ("", $0) }))
        }
    }
}
