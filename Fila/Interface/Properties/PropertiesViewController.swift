import AlertController
import FilaBackendKit
import FilaBackendUI
import FilaClient
import FilaFormats
import FilaMedia
import FilaProtocol
import SnapKit
import Then
import UIKit

final class PropertiesViewController: TabContentViewController {
    private enum Section: Hashable {
        case item, size, dates, permissions, flags, link, extendedAttributes, identity, advanced, media, checksums

        var title: String? {
            switch self {
            case .item, .advanced: nil
            case .size: String(localized: "Size")
            case .dates: String(localized: "Dates")
            case .permissions: String(localized: "Permissions")
            case .flags: String(localized: "Flags")
            case .link: String(localized: "Link")
            case .extendedAttributes: String(localized: "Extended Attributes")
            case .identity: String(localized: "Identity")
            case .media: String(localized: "Media")
            case .checksums: String(localized: "Checksums")
            }
        }
    }

    private enum Action: Hashable {
        case mode, owner, group, flags, advanced, calculateChecksums, cancelChecksums
        case extendedAttribute(String)
    }

    private enum Row: Hashable {
        case summary
        case fact(label: String, value: String, isMonospaced: Bool)
        case disclosure(label: String, value: String, action: Action)
        case recursive(Bool)
        case note(String)

        static func plain(_ label: String, _ value: String) -> Row { .fact(label: label, value: value, isMonospaced: false) }
        static func mono(_ label: String, _ value: String) -> Row { .fact(label: label, value: value, isMonospaced: true) }
    }

    private struct Item: Hashable {
        let section: Section
        let row: Row
    }

    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .positional
        formatter.zeroFormattingBehavior = .pad
        return formatter
    }()

    private let link: any LocalFileAccess
    private let table = UITableView(frame: .zero, style: .insetGrouped)
    private var dataSource: TitledTableDataSource<Section, Item>!

    private let showsAdvanced: Bool
    private var details: FileDetails
    private var didChange: ((FileDetails) -> Void)?
    private var refreshTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var checksumTask: Task<FileChecksums, Error>?
    private var checksums: FileChecksums?
    private var mediaTask: Task<Void, Never>?
    private var mediaInformation: FileMediaInformation?
    private var folderTask: Task<Void, Never>?
    private var folderTotals: FolderSize.Totals?
    private var previewImage: UIImage?
    private var previewMaximumSide: CGFloat = 192
    private var applyRecursively = false

    init(details: FileDetails, link: any LocalFileAccess, showsAdvanced: Bool = false) {
        self.details = details
        self.link = link
        self.showsAdvanced = showsAdvanced
        super.init(nibName: nil, bundle: nil)
        title = showsAdvanced ? String(localized: "Advanced Information") : String(localized: "Properties")
        if !showsAdvanced {
            installActionsMenu()
            let screen = PathBarView.Crumb(title: title ?? "", icon: UIImage(systemName: "info.circle"))
            decorationSource = details.node.kind == .directory
                ? LocalPathDecoration(directory: details.path, screen: screen)
                : LocalPathDecoration(path: details.path, icon: FilePresentation.image(for: details.node), screen: screen)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        previewTask?.cancel(); refreshTask?.cancel(); checksumTask?.cancel(); mediaTask?.cancel(); folderTask?.cancel()
    }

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
        if !showsAdvanced { countFolder() }
        rebuild()
        if !showsAdvanced { loadPreview() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshTask?.cancel()
        let path = details.path
        refreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await link.details(of: path)
                guard !Task.isCancelled else { return }
                let previous = details.node, current = updated.node
                if previous.inode != current.inode || previous.size != current.size
                    || previous.modified != current.modified || previous.kind != current.kind
                {
                    checksumTask?.cancel(); checksumTask = nil; checksums = nil
                    mediaInformation = nil; previewImage = nil
                }
                let restartsCount = previous.inode != current.inode || previous.kind != current.kind
                details = updated
                if restartsCount, !showsAdvanced { countFolder() }
                rebuild()
                if !showsAdvanced { loadPreview(); loadMediaInformation() }
            } catch {
                guard !Task.isCancelled else { return }
                FeedbackAlert.show(String(localized: "Unable to Read Item"), message: FailureMessage.text(for: error))
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true || isMovingFromParent {
            checksumTask?.cancel(); mediaTask?.cancel(); previewTask?.cancel(); folderTask?.cancel()
        }
    }

    private func countFolder() {
        folderTask?.cancel(); folderTask = nil; folderTotals = nil
        guard details.node.kind == .directory else { return }
        let path = details.path
        folderTask = Task { [weak self] in
            let totals = await FolderSize.count(path, session: .shared) { totals in
                guard let self, !Task.isCancelled, details.path == path else { return }
                folderTotals = totals
                rebuild(animated: false)
            }
            guard let self, !Task.isCancelled, details.path == path, let totals else { return }
            folderTotals = totals
            folderTask = nil
            rebuild(animated: false)
        }
    }

    private func loadPreview() {
        previewTask?.cancel()
        let path = details.path, node = details.node
        previewTask = Task { [weak self] in
            var image: UIImage?
            var maximumSide = FilePresentation.largeSide
            switch await FilePresentation.picture(for: path, node: node, session: .shared, large: true) {
            case let .icon(icon)?:
                image = icon
            case let .thumbnail(thumbnail)?:
                image = FilePresentation.edged(thumbnail)
                maximumSide = 512
            case nil:
                if node.isNavigable,
                   let decoration = await SystemCapabilities.applications?.decorationLookup(),
                   let identifier = decoration(path)?.applicationIdentifier,
                   let artwork = SystemCapabilities.applicationArtwork
                {
                    image = await artwork.icon(for: identifier)
                }
                if image == nil, case let .device(type) = FilePresentation.icon(for: node) {
                    image = await DeviceIcons.largeImage(for: type)
                }
            }
            guard !Task.isCancelled, let self, details.path == path, let image else { return }
            previewImage = image
            previewMaximumSide = maximumSide
            var snapshot = dataSource.snapshot()
            let summary = Item(section: .item, row: .summary)
            guard snapshot.indexOfItem(summary) != nil else { return }
            snapshot.reconfigureItems([summary])
            // Synchronous overload (`completion:`) keeps all applies on the main queue (#30).
            dataSource.apply(snapshot, animatingDifferences: false, completion: nil)
        }
    }

    private func installActionsMenu() {
        let path = details.path, node = details.node
        let actions = FileActions(presenter: self, directory: (path as NSString).deletingLastPathComponent) { [weak self] in
            self?.dismiss(animated: true)
        }
        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] complete in
                guard let self else { complete([]); return }
                complete(actions.menuElements(
                    for: path,
                    node: node,
                    trailing: [settingsMenuElement],
                    includesProperties: false,
                ))
            },
        ]))
        more.title = String(localized: "More")
        more.accessibilityLabel = String(localized: "More")
        trailingNavigationItems = [more]
    }

    private func buildDataSource() {
        table.register(UITableViewCell.self, forCellReuseIdentifier: "Row")
        table.register(PropertiesPreviewCell.self, forCellReuseIdentifier: "Preview")
        dataSource = TitledTableDataSource(tableView: table) { [weak self] table, indexPath, item in
            let cell = table.dequeueReusableCell(withIdentifier: item.row == .summary ? "Preview" : "Row", for: indexPath)
            cell.accessoryView = nil
            cell.accessoryType = .none
            cell.selectionStyle = .none

            switch item.row {
            case .summary:
                guard let self, let preview = cell as? PropertiesPreviewCell else { return cell }
                preview.show(
                    image: previewImage ?? FilePresentation.largeImage(for: FilePresentation.icon(for: details.node)),
                    title: URL(fileURLWithPath: details.path).lastPathComponent,
                    kind: Self.name(of: details.node.kind),
                    maximumSide: previewMaximumSide,
                )
                return preview
            case let .fact(label, value, isMonospaced):
                var content = UIListContentConfiguration.valueCell()
                content.text = label
                content.secondaryText = value
                content.secondaryTextProperties.numberOfLines = 0
                content.prefersSideBySideTextAndSecondaryText = true
                if isMonospaced {
                    content.secondaryTextProperties.font = FilaUI.Font.monospacedValue
                    content.secondaryTextProperties.lineBreakMode = .byCharWrapping
                }
                cell.contentConfiguration = content
                if item.section == .checksums {
                    cell.accessoryType = .disclosureIndicator
                    cell.selectionStyle = .default
                }
            case let .disclosure(label, value, _):
                var content = UIListContentConfiguration.valueCell()
                content.text = label
                content.secondaryText = value.isEmpty ? nil : value
                content.secondaryTextProperties.numberOfLines = 0
                cell.contentConfiguration = content
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = .default
            case let .recursive(isOn):
                var content = UIListContentConfiguration.cell()
                content.text = String(localized: "Apply to Enclosed Items")
                content.textProperties.numberOfLines = 0
                cell.contentConfiguration = content
                cell.accessoryView = UISwitch.filaToggle(isOn: isOn, label: content.text) { [weak self] in
                    self?.applyRecursively = $0
                }
            case let .note(text):
                var content = UIListContentConfiguration.cell()
                content.text = text
                content.textProperties.color = .secondaryLabel
                content.textProperties.numberOfLines = 0
                cell.contentConfiguration = content
            }
            return cell
        }
        dataSource.header = { $0.title }
        dataSource.footer = { [weak self] section in
            switch section {
            case .item: self?.details.path
            case .checksums:
                self?.checksums == nil
                    ? String(localized: "Calculate checksums to compare files.")
                    : String(localized: "Tap a checksum to view it in full. Touch and hold to copy.")
            default: nil
            }
        }
    }

    private func rebuild(animated: Bool = true) {
        let sections: [(Section, [Row])]
        if showsAdvanced {
            sections = [(.flags, flagRows()), (.extendedAttributes, extendedAttributeRows()), (.identity, identityRows())]
        } else {
            var summary: [(Section, [Row])] = [
                (.item, itemRows()), (.size, sizeRows()), (.permissions, permissionRows()), (.dates, dateRows()),
            ]
            if details.node.kind == .regular {
                let media = mediaRows()
                if !media.isEmpty { summary.insert((.media, media), at: 2) }
                if let checksums {
                    summary.append((.checksums, [
                        .mono("MD5", checksums.md5), .mono("SHA-1", checksums.sha1), .mono("SHA-256", checksums.sha256),
                    ]))
                } else {
                    summary.append((.checksums, [.disclosure(
                        label: checksumTask == nil ? String(localized: "Calculate Checksums") : String(localized: "Cancel Calculation"),
                        value: checksumTask == nil ? "MD5, SHA-1, SHA-256" : String(localized: "Calculating…"),
                        action: checksumTask == nil ? .calculateChecksums : .cancelChecksums,
                    )]))
                }
            }
            if details.node.link != nil { summary.append((.link, linkRows())) }
            summary.append((.advanced, [.disclosure(
                label: String(localized: "Advanced Information"),
                value: String(localized: "Flags, extended attributes and identity"),
                action: .advanced,
            )]))
            sections = summary
        }

        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        for (section, rows) in sections {
            snapshot.appendSections([section])
            snapshot.appendItems(rows.map { Item(section: section, row: $0) }, toSection: section)
        }
        if snapshot.sectionIdentifiers.contains(.checksums),
           dataSource.snapshot().sectionIdentifiers.contains(.checksums)
        {
            snapshot.reloadSections([.checksums])
        }
        dataSource.apply(snapshot, animatingDifferences: animated)
    }

    private func mediaRows() -> [Row] {
        guard let info = mediaInformation else { return [] }
        var rows: [Row] = []
        if let width = info.width, let height = info.height, width > 0, height > 0 {
            rows.append(.plain(
                String(localized: "Resolution"),
                "\(width.formatted(.number.precision(.fractionLength(0)))) × \(height.formatted(.number.precision(.fractionLength(0))))",
            ))
        }
        if let duration = info.duration {
            rows.append(.plain(String(localized: "Duration"), Self.durationFormatter.string(from: duration) ?? ""))
        }
        if let rate = info.frameRate {
            rows.append(.plain(String(localized: "Frame Rate"), String(localized: "\(rate.formatted(.number.precision(.fractionLength(0 ... 3)))) fps")))
        }
        return rows
    }

    private func itemRows() -> [Row] {
        var rows: [Row] = [.summary]
        if details.isDestructionProtected {
            rows.append(.note(String(localized: "The device needs this item to start up, so Fila will not delete, move or replace it. You can still edit what is inside it.")))
        }
        if details.node.isImmutable {
            rows.append(.note(String(localized: "This item is locked. Unlock it under Flags in Advanced Information to change or delete it.")))
        }
        return rows
    }

    private func sizeRows() -> [Row] {
        guard details.node.kind == .directory else {
            return [
                .plain(String(localized: "Size"), Self.bytes(details.node.size)),
                .plain(String(localized: "On Disk"), Self.bytes(details.node.allocatedSize)),
            ]
        }
        let counting = folderTask != nil
        guard let totals = folderTotals else {
            let placeholder = String(localized: "Counting…")
            return [.plain(String(localized: "Size"), placeholder), .plain(String(localized: "On Disk"), placeholder)]
        }
        func value(_ bytes: Int64) -> String {
            counting ? String(localized: "\(FilePresentation.byteLabel(bytes)) (Counting…)") : Self.bytes(bytes)
        }
        let count = totals.items.formatted()
        var rows: [Row] = [
            .plain(String(localized: "Size"), value(totals.size)),
            .plain(String(localized: "On Disk"), value(totals.allocatedSize)),
            .plain(String(localized: "Items"), counting ? String(localized: "\(count) (Counting…)") : count),
        ]
        if !counting, totals.unreadableFolders > 0 {
            rows.append(.note(String(localized: "Some folders inside could not be read, so these totals leave out what they contain.")))
        }
        return rows
    }

    private func dateRows() -> [Row] {
        [
            .plain(String(localized: "Modified"), Self.date(details.node.modified)),
            .plain(String(localized: "Created"), Self.date(details.node.created)),
            .plain(String(localized: "Accessed"), Self.date(details.node.accessed)),
        ]
    }

    private var isSandboxed: Bool {
        FileSession.shared.hello?.backend == .local(reach: .container)
    }

    private func permissionRows() -> [Row] {
        var rows: [Row] = [
            .disclosure(label: String(localized: "Mode"), value: "\(Self.rwx(details.node.mode))  \(String(format: "%04o", details.node.mode & 0o7777))", action: .mode),
        ]
        if isSandboxed {
            rows.append(.plain(String(localized: "Owner"), Self.owner(details.node.ownerID)))
            rows.append(.plain(String(localized: "Group"), Self.group(details.node.groupID)))
        } else {
            rows.append(.disclosure(label: String(localized: "Owner"), value: Self.owner(details.node.ownerID), action: .owner))
            rows.append(.disclosure(label: String(localized: "Group"), value: Self.group(details.node.groupID), action: .group))
        }
        if details.hasAccessControlList { rows.append(.plain(String(localized: "Access Control List"), String(localized: "Present"))) }
        if details.node.kind == .directory { rows.append(.recursive(applyRecursively)) }
        return rows
    }

    private func flagRows() -> [Row] {
        let flags = details.node.systemFlags
        let enabled = FileFlagsEditorViewController.flags.filter { flags & $0.mask != 0 }.map(\.label)
        var rows: [Row] = isSandboxed
            ? [.plain(String(localized: "Flags"), enabled.isEmpty ? String(localized: "None") : enabled.joined(separator: ", "))]
            : [.disclosure(
                label: String(localized: "Edit Flags"),
                value: enabled.isEmpty ? String(localized: "None") : enabled.joined(separator: ", "),
                action: .flags,
            )]
        if !isSandboxed, details.node.kind == .directory { rows.append(.recursive(applyRecursively)) }
        let system = [(UInt32(SF_IMMUTABLE), "schg"), (UInt32(SF_APPEND), "sappnd"), (UInt32(SF_ARCHIVED), "arch")]
            .compactMap { flags & $0.0 != 0 ? $0.1 : nil }
        if !system.isEmpty { rows.append(.mono(String(localized: "System Flags"), system.joined(separator: ", "))) }
        if flags != 0 { rows.append(.mono(String(localized: "Raw Value"), String(format: "0x%08x", flags))) }
        return rows
    }

    private func linkRows() -> [Row] {
        guard let link = details.node.link else { return [] }
        return [
            .mono(String(localized: "Target"), link.target),
            .plain(String(localized: "Resolves To"), link.resolvedKind.map(Self.name(of:)) ?? String(localized: "Does not exist")),
        ]
    }

    private func extendedAttributeRows() -> [Row] {
        guard !details.extendedAttributes.isEmpty else {
            return [.note(String(localized: "This item has no extended attributes."))]
        }
        return details.extendedAttributes.map {
            .disclosure(label: $0.name, value: Self.bytes($0.byteCount), action: .extendedAttribute($0.name))
        }
    }

    private func identityRows() -> [Row] {
        [
            .plain(String(localized: "Hard Links"), String(details.node.linkCount)),
            .mono(String(localized: "Inode"), String(details.node.inode)),
            .mono(String(localized: "Resolved Path"), details.path),
        ]
    }

    private func apply(_ change: AttributeChange) {
        var change = change
        if details.node.kind == .directory { change.isRecursive = applyRecursively }
        let path = details.path, link = link, didChange = didChange
        Task { [weak self] in
            do {
                let outcome = try await link.setAttributes(change, at: path)
                let refreshed = try await link.details(of: path)
                await MainActor.run {
                    self?.details = refreshed
                    self?.rebuild()
                    didChange?(refreshed)
                    let unchanged = outcome.unchangedSharedFiles
                    if unchanged > 0 {
                        self?.presentMessage(
                            String(
                                localized: "Some Files Were Not Changed",
                                comment: "Title of the notice after a recursive change in Properties skipped hard-linked files.",
                            ),
                            message: String(
                                localized: "Files with more than one name were left unchanged: \(unchanged). Their other names may be outside this folder.",
                                comment: "Message after a recursive change in Properties skipped hard-linked files; the number is how many.",
                            ),
                        )
                    }
                }
            } catch {
                await MainActor.run { self?.rebuild(); self?.report(error) }
            }
        }
    }

    private func open(_ action: Action) {
        switch action {
        case .calculateChecksums: calculateChecksums()
        case .cancelChecksums: checksumTask?.cancel()
        case .mode:
            navigationController?.pushViewController(
                ModeEditorViewController(mode: details.node.mode) { [weak self] in self?.apply(AttributeChange(mode: $0)) },
                animated: true,
            )
        case .owner:
            promptForIdentifier(title: String.LocalizationValue("Owner"), current: details.node.ownerID) { [weak self] in
                self?.apply(AttributeChange(ownerID: uid_t($0)))
            }
        case .group:
            promptForIdentifier(title: String.LocalizationValue("Group"), current: details.node.groupID) { [weak self] in
                self?.apply(AttributeChange(groupID: gid_t($0)))
            }
        case .flags:
            pushDetail(FileFlagsEditorViewController(flags: details.node.systemFlags) { [weak self] in
                self?.apply(AttributeChange(systemFlags: $0))
            })
        case .advanced:
            let advanced = PropertiesViewController(details: details, link: link, showsAdvanced: true)
            advanced.applyRecursively = applyRecursively
            advanced.didChange = { [weak self] in self?.details = $0; self?.rebuild() }
            pushDetail(advanced)
        case let .extendedAttribute(name): showAttribute(named: name)
        }
    }

    private func calculateChecksums() {
        guard checksumTask == nil else { return }
        let path = details.path, link = link
        let task = Task.detached(priority: .utility) {
            let descriptor = try await link.open(path, flags: O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
            defer { close(descriptor) }
            return try FileChecksums.read(descriptor: descriptor)
        }
        checksumTask = task
        rebuild()
        Task { [weak self] in
            let result = await task.result
            guard let self, checksumTask == task else { return }
            checksumTask = nil
            if !task.isCancelled {
                switch result {
                case let .success(value): checksums = value
                case let .failure(error):
                    let message = (error as? POSIXError)?.code == .EBUSY
                        ? String(localized: "The file changed during calculation. Try again.")
                        : FailureMessage.text(for: error)
                    FeedbackAlert.show(String(localized: "Unable to Calculate Checksums"), message: message)
                }
            }
            rebuild()
        }
    }

    private func loadMediaInformation() {
        mediaTask?.cancel()
        guard details.node.kind == .regular else { return }
        let format = FilePresentation.format(of: details.node)
        guard format == .image || format == .audio || format == .video else { return }
        let path = details.path, name = details.node.name, link = link
        mediaTask = Task { [weak self] in
            let worker = Task.detached(priority: .utility) {
                let descriptor = try await link.open(path, flags: O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
                defer { close(descriptor) }
                return try await FileMediaInformation.read(descriptor: descriptor, name: name)
            }
            let result = try? await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self else { return }
            mediaInformation = result
            rebuild()
        }
    }

    private func promptForIdentifier(title: String.LocalizationValue, current: UInt32, apply: @escaping (UInt32) -> Void) {
        let alert = AlertInputViewController(
            title: title,
            message: String.LocalizationValue("Enter a numeric ID. 0 is root, 501 is mobile."),
            placeholder: String.LocalizationValue("Numeric ID"),
            text: String(current),
            doneButtonText: String.LocalizationValue("Set"),
        ) { [weak self] text in
            // Reject UInt32.max (`(uid_t)-1`), which chown(2) treats as no-op.
            guard let value = UInt32(text), value != UInt32.max else {
                self?.presentMessage(String(localized: "Invalid ID"), message: String(localized: "Enter a number from 0 to 4294967294."))
                return
            }
            apply(value)
        }
        present(alert, animated: true)
    }

    private func showAttribute(named name: String) {
        let path = details.path, link = link
        Task { [weak self] in
            do {
                let value = try await link.extendedAttribute(name, at: path)
                await MainActor.run {
                    var format = PropertyListSerialization.PropertyListFormat.binary
                    let viewer: UIViewController = if let object = try? PropertyListBudget.parse(value, format: &format) {
                        PropertyListEditorViewController(title: name, value: PropertyListValue(object))
                    } else {
                        AttributeValueViewController(name: name, value: value)
                    }
                    self?.navigationController?.pushViewController(viewer, animated: true)
                }
            } catch {
                await MainActor.run { self?.report(error) }
            }
        }
    }

    private func report(_ error: Error) {
        presentMessage(String(localized: "Unable to Change Item"), message: FailureMessage.text(for: error, whileWriting: true))
    }

    private static func bytes(_ count: Int64) -> String {
        String(format: String(localized: "%@ (%lld bytes)"), FilePresentation.byteLabel(count), count)
    }

    private static func date(_ interval: Double) -> String {
        guard interval > 0 else { return String(localized: "Not recorded") }
        return Date(timeIntervalSince1970: interval).formatted(date: .abbreviated, time: .standard)
    }

    static func rwx(_ mode: mode_t) -> String {
        var chars = [6, 3, 0].flatMap { shift in
            zip([2, 1, 0], ["r", "w", "x"] as [Character]).map { bit, c in (mode >> mode_t(shift + bit)) & 1 == 1 ? c : "-" }
        }
        if mode & mode_t(S_ISUID) != 0 { chars[2] = mode & 0o100 != 0 ? "s" : "S" }
        if mode & mode_t(S_ISGID) != 0 { chars[5] = mode & 0o010 != 0 ? "s" : "S" }
        if mode & mode_t(S_ISVTX) != 0 { chars[8] = mode & 0o001 != 0 ? "t" : "T" }
        return String(chars)
    }

    private static func owner(_ uid: uid_t) -> String {
        getpwuid(uid).map { "\(String(cString: $0.pointee.pw_name)) (\(uid))" } ?? String(uid)
    }

    private static func group(_ gid: gid_t) -> String {
        getgrgid(gid).map { "\(String(cString: $0.pointee.gr_name)) (\(gid))" } ?? String(gid)
    }

    static func name(of kind: FileKind) -> String {
        switch kind {
        case .regular: String(localized: "File")
        case .directory: String(localized: "Folder")
        case .symbolicLink: String(localized: "Symbolic Link")
        case .fifo: String(localized: "Named Pipe")
        case .socket: String(localized: "Socket")
        case .blockDevice: String(localized: "Block Device")
        case .characterDevice: String(localized: "Character Device")
        case .unknown: String(localized: "Unknown")
        }
    }
}

extension PropertiesViewController: UITableViewDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        if case let .disclosure(_, _, action) = item.row {
            open(action)
        } else if item.section == .checksums, case let .fact(label, value, _) = item.row {
            let alert = AlertViewController(title: .init(label), message: .init(value)) { context in
                context.addAction(title: String.LocalizationValue("Close")) { context.dispose() }
                context.addAction(title: String.LocalizationValue("Copy"), attribute: .accent) {
                    context.dispose { Self.copy(value) }
                }
            }
            present(alert, animated: true)
        }
    }

    func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let row = dataSource.itemIdentifier(for: indexPath)?.row else { return nil }
        let value: String
        switch row {
        case .summary:
            let path = details.path
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
                UIMenu(title: String(localized: "Copy"), children: [
                    UIAction(title: String(localized: "File Name"), image: UIImage(systemName: "textformat")) { _ in Self.copy((path as NSString).lastPathComponent) },
                    UIAction(title: String(localized: "Path"), image: UIImage(systemName: "text.quote")) { _ in Self.copy(path) },
                ])
            }
        case let .fact(_, text, _): value = text
        case let .disclosure(label, text, action):
            switch action {
            case .advanced, .calculateChecksums, .cancelChecksums: return nil
            case .extendedAttribute: value = label
            case .mode, .owner, .group, .flags: value = text
            }
        case .recursive, .note: return nil
        }
        guard !value.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in Self.copy(value) }])
        }
    }

    private static func copy(_ text: String) {
        UIPasteboard.general.string = text
        Toast.show(String(localized: "Copied"))
    }
}
