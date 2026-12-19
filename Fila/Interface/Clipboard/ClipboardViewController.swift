import AlertController
import FilaBackendKit
import FilaBackendUI
import FilaClient
import FilaProtocol
import SnapKit
import UIKit

final class ClipboardViewController: TabContentViewController {
    var onReveal: ((FileLocation) -> Void)?

    private enum Status {
        case checking, present(FileEntry), missing, unknown(String)
    }

    private enum Section: Hashable { case items, missing }
    private struct Entry: Hashable { let location: FileLocation; let occurrence: Int }
    private enum Item: Hashable { case entry(Entry), removeMissing }

    private let clipboard: FileClipboard
    private let session = FileSession.shared
    private let table = UITableView(frame: .zero, style: .insetGrouped)
    private var dataSource: TitledTableDataSource<Section, Item>!
    private var items: [FileLocation] = []
    private var statuses: [FileLocation: Status] = [:]
    private var survey: Task<Void, Never>?

    private var entries: [Entry] {
        var seen: [FileLocation: Int] = [:]
        return items.map { item in
            let occurrence = seen[item, default: 0]
            seen[item] = occurrence + 1
            return Entry(location: item, occurrence: occurrence)
        }
    }

    private var missingItems: [FileLocation] {
        items.filter { if case .missing? = statuses[$0] { true } else { false } }
    }

    init(clipboard: FileClipboard) {
        self.clipboard = clipboard
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Clipboard")
        trailingNavigationItems = [Self.actionsItem(menu: UIMenu(children: [
            UIAction(title: String(localized: "Clear"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                self?.confirmClear()
            },
        ]))]
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        table.delegate = self
        buildDataSource()
        view.addSubview(table)
        table.snp.makeConstraints {
            $0.top.bottom.equalToSuperview()
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
        installModalDoneButton()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        survey?.cancel()
    }

    private func buildDataSource() {
        table.register(UITableViewCell.self, forCellReuseIdentifier: "Row")
        dataSource = TitledTableDataSource(tableView: table) { [weak self] table, indexPath, item in
            let cell = table.dequeueReusableCell(withIdentifier: "Row", for: indexPath)
            cell.accessoryType = .none
            guard case let .entry(entry) = item else {
                var content = UIListContentConfiguration.cell()
                content.text = String(localized: "Remove Missing Items")
                content.textProperties.color = .systemRed
                cell.contentConfiguration = content
                cell.selectionStyle = .default
                return cell
            }
            let status = self?.statuses[entry.location] ?? .checking
            let note = Self.detail(for: status)
            var content = UIListContentConfiguration.subtitleCell()
            content.text = entry.location.path.name ?? Self.backendName(entry.location.backend)
            content.textProperties.lineBreakMode = .byTruncatingMiddle
            content.secondaryText = note?.text ?? Self.origin(of: entry.location)
            content.secondaryTextProperties.numberOfLines = 1
            content.secondaryTextProperties.lineBreakMode = .byTruncatingMiddle
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .subheadline)
            content.secondaryTextProperties.color = note?.color ?? .secondaryLabel
            content.image = Self.image(for: status)
            let iconSize = CGSize(width: FilaUI.IconSize.file, height: FilaUI.IconSize.file)
            content.imageProperties.maximumSize = iconSize
            content.imageProperties.reservedLayoutSize = iconSize
            cell.contentConfiguration = content
            cell.selectionStyle = self?.onReveal == nil ? .none : .default
            return cell
        }
        dataSource.header = { [weak self] section in
            guard let self, section == .items, !items.isEmpty else { return nil }
            let operation = clipboard.isCut ? String(localized: "Move") : String(localized: "Copy")
            let count = items.count == 1
                ? String(localized: "1 item")
                : String(format: String(localized: "%lld items"), Int64(items.count))
            return "\(operation) \(count)"
        }
        dataSource.footer = { [weak self] section in self?.footer(for: section) }
    }

    private func applySnapshot() {
        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        snapshot.appendSections([.items])
        snapshot.appendItems(entries.map(Item.entry), toSection: .items)
        if !missingItems.isEmpty {
            snapshot.appendSections([.missing])
            snapshot.appendItems([.removeMissing], toSection: .missing)
        }
        let existing = Set(dataSource.snapshot().sectionIdentifiers)
        snapshot.reloadSections(snapshot.sectionIdentifiers.filter(existing.contains))
        dataSource.apply(snapshot, animatingDifferences: true)
        table.backgroundView = items.isEmpty ? StatusView(content: .message(
            symbol: "doc.on.clipboard",
            title: String(localized: "Clipboard Is Empty"),
            detail: String(localized: "Items you copy or move wait here until you paste them."),
        )) : nil
    }

    private func reload() {
        items = clipboard.items
        statuses = statuses.filter { items.contains($0.key) }
        navigationItem.rightBarButtonItem?.isEnabled = !items.isEmpty
        if dataSource.snapshot().sectionIdentifiers.isEmpty { applySnapshot() }
        survey?.cancel()
        let items = items
        survey = Task { [weak self] in
            var received: [FileLocation: Status] = [:]
            for item in items {
                guard let self, !Task.isCancelled else { return }
                received[item] = await Self.status(of: item, session: session)
            }
            guard let self, !Task.isCancelled, self.items == items else { return }
            statuses = received
            applySnapshot()
        }
    }

    private static func status(of item: FileLocation, session: FileSession) async -> Status {
        do {
            if item.backend == session.local.id {
                let details = try await session.perform(retryOnDisconnect: true) {
                    try await $0.details(of: session.local.absolutePath(item.path))
                }
                return .present(FileEntry(node: details.node))
            }
            guard let backend = BackendComposition.fileBackends.first(where: { $0.id == item.backend }) else {
                return .missing
            }
            return try await .present(backend.fileService().details(item.path))
        } catch let failure as FilaFailure where failure.code == .notFound || failure.systemError == ENOENT {
            return .missing
        } catch {
            return .unknown(FailureMessage.text(for: error))
        }
    }

    private func remove(_ item: FileLocation) {
        clipboard.remove(item)
        statuses[item] = nil
        reload()
        applySnapshot()
    }

    private func removeMissing() {
        missingItems.forEach(clipboard.remove)
        reload()
        applySnapshot()
    }

    private func confirmClear() {
        let alert = AlertViewController(
            title: String.LocalizationValue("Clear Clipboard?"),
            message: String.LocalizationValue("Your files stay where they are. You will have nothing left to paste."),
        ) { [weak self] context in
            context.addAction(title: String.LocalizationValue("Cancel")) { context.dispose() }
            context.addAction(title: String.LocalizationValue("Clear"), attribute: .accent) {
                context.dispose {
                    self?.clipboard.clear()
                    self?.reload()
                }
            }
        }
        present(alert, animated: true)
    }

    private func footer(for section: Section) -> String? {
        guard section == .items, !items.isEmpty, !missingItems.isEmpty else { return nil }
        guard missingItems.count > 1 else {
            return String(localized: "One of these items no longer exists. Remove it from the clipboard before pasting.")
        }
        return String(
            format: String(localized: "%lld of these items no longer exist. Remove them from the clipboard before pasting."),
            Int64(missingItems.count),
        )
    }

    private static func origin(of item: FileLocation) -> String {
        let local = FileSession.shared.local
        if item.backend == local.id {
            return (local.absolutePath(item.path) as NSString).deletingLastPathComponent
        }
        let parent = item.path.parent?.description ?? ""
        let name = backendName(item.backend)
        return parent.isEmpty ? name : name + " › " + parent
    }

    private static func backendName(_ id: BackendID) -> String {
        BackendComposition.backends.first { $0.id == id }?.root.displayName ?? id.rawValue
    }

    private static func detail(for status: Status) -> (text: String, color: UIColor)? {
        switch status {
        case .checking: (String(localized: "Checking…"), .tertiaryLabel)
        case .present: nil
        case .missing: (String(localized: "This item no longer exists."), .systemRed)
        case let .unknown(reason): (reason, .secondaryLabel)
        }
    }

    private static func image(for status: Status) -> UIImage? {
        switch status {
        case .checking, .unknown: FilePresentation.image(for: .artwork("document"))
        case .missing: FilePresentation.image(for: .artwork("broken-link"))
        case let .present(entry): FilePresentation.image(kind: entry.entersDirectory ? .directory : .regular, name: entry.name)
        }
    }
}

extension ClipboardViewController: UITableViewDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case let .entry(entry):
            guard let onReveal else { return }
            dismiss(animated: true) { onReveal(entry.location) }
        case .removeMissing: removeMissing()
        case nil: break
        }
    }

    func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard case let .entry(entry)? = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let action = UIContextualAction(style: .destructive, title: String(localized: "Remove")) { [weak self] _, _, done in
            self?.remove(entry.location)
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [action])
    }
}
