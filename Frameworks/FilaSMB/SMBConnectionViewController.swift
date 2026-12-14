import AlertController
import FilaCore
import UIKit

final class SMBConnectionViewController: UITableViewController {
    private enum Section: Int, CaseIterable {
        case server, account, name

        var title: String {
            let bundle = SMBBackend.bundle
            switch self {
            case .server: return String(localized: "Server", bundle: bundle)
            case .account: return String(localized: "Account", bundle: bundle)
            case .name: return String(localized: "Name", bundle: bundle)
            }
        }
    }

    private enum Row: Hashable {
        case host, port, share, chooseShare, guest, domain, username, password, name
    }

    private let module: FilaSMBModule
    private let existing: SMBBackend?
    private var profile: SMBProfile
    /// `.none` keeps the stored password; `.some` replaces it on save.
    private var password: String??
    private var isStoredPasswordPresent = false
    private var accountBeforeGuest: (username: String, domain: String?)?
    private var work: Task<Void, Never>?
    private var bundle: Bundle { SMBBackend.bundle }

    init(module: FilaSMBModule, existing: SMBBackend?) {
        self.module = module
        self.existing = existing
        profile = existing?.profile ?? SMBProfile(name: "", host: "", share: "", username: "")
        super.init(style: .insetGrouped)
        title = existing == nil
            ? String(localized: "Add SMB Share", bundle: bundle)
            : String(localized: "Edit SMB Share", bundle: bundle)
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "xmark"),
            primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) },
        )
        navigationItem.leftBarButtonItem?.accessibilityLabel = String(localized: "Cancel", bundle: bundle)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            primaryAction: UIAction(title: String(localized: "Save", bundle: bundle)) { [weak self] _ in self?.save() },
        ).then { $0.style = .done }
        if let existing, let store = module.store {
            isStoredPasswordPresent = (try? store.password(for: existing.profile)) != nil
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    deinit { work?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        tableView.register(FormFieldCell.self, forCellReuseIdentifier: "field")
        tableView.keyboardDismissMode = .interactive
        refreshSaveButton()
    }

    private func refreshSaveButton() {
        navigationItem.rightBarButtonItem?.isEnabled = profile.validationFailure == nil
    }

    private var canChooseShare: Bool {
        switch profile.validationFailure {
        case .hostMissing, .hostInvalid, .portInvalid: false
        case .shareMissing, .shareInvalid, .usernameMissing, nil: true
        }
    }

    // MARK: - Rows

    private func rows(in section: Section) -> [Row] {
        switch section {
        case .server: [.host, .port, .share, .chooseShare]
        case .account: profile.isGuest ? [.guest] : [.guest, .domain, .username, .password]
        case .name: [.name]
        }
    }

    private func indexPath(of row: Row) -> IndexPath? {
        for section in Section.allCases {
            if let index = rows(in: section).firstIndex(of: row) {
                return IndexPath(row: index, section: section.rawValue)
            }
        }
        return nil
    }

    private func fieldCell(for row: Row) -> FormFieldCell? {
        indexPath(of: row).flatMap { tableView.cellForRow(at: $0) as? FormFieldCell }
    }

    private func reloadNamePlaceholder() {
        guard profile.name.isEmpty else { return }
        fieldCell(for: .name)?.setPlaceholder(field(for: .name).placeholder)
    }

    override func numberOfSections(in _: UITableView) -> Int { Section.allCases.count }

    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        rows(in: Section(rawValue: section)!).count
    }

    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        Section(rawValue: section)!.title
    }

    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch Section(rawValue: section)! {
        case .server:
            String(localized: "Uses SMB 2 on port 445. SMB 1 is not supported.", bundle: bundle)
        case .account:
            profile.isGuest
                ? String(localized: "Guest access has no username or password. Servers that require an account will refuse it.", bundle: bundle)
                : String(localized: "The password is kept in this device's keychain and never written anywhere else.", bundle: bundle)
        case .name:
            existing == nil
                ? nil
                : String(localized: "Changing the server or share creates a new sidebar item with its own favorites.", bundle: bundle)
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = rows(in: Section(rawValue: indexPath.section)!)[indexPath.row]
        switch row {
        case .chooseShare:
            let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
            var content = UIListContentConfiguration.cell()
            content.text = String(localized: "Choose Share…", bundle: bundle)
            content.textProperties.color = canChooseShare ? .tintColor : .secondaryLabel
            cell.contentConfiguration = content
            cell.accessoryView = nil
            cell.selectionStyle = canChooseShare ? .default : .none
            return cell
        case .guest:
            let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
            var content = UIListContentConfiguration.cell()
            content.text = String(localized: "Connect as Guest", bundle: bundle)
            cell.contentConfiguration = content
            cell.accessoryView = UISwitch().then {
                $0.isOn = profile.isGuest
                $0.accessibilityLabel = content.text
                $0.addAction(UIAction { [weak self] action in
                    guard let self, let toggle = action.sender as? UISwitch else { return }
                    setGuest(toggle.isOn)
                }, for: .valueChanged)
            }
            cell.selectionStyle = .none
            return cell
        case .host, .port, .share, .domain, .username, .password, .name:
            let cell = tableView.dequeueReusableCell(withIdentifier: "field", for: indexPath) as! FormFieldCell
            cell.configure(field(for: row)) { [weak self] in self?.apply($0, to: row) }
            return cell
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let row = rows(in: Section(rawValue: indexPath.section)!)[indexPath.row]
        if row == .chooseShare {
            guard canChooseShare else { return }
            view.endEditing(true)
            chooseShare()
        } else {
            (tableView.cellForRow(at: indexPath) as? FormFieldCell)?.beginEditing()
        }
    }

    private func setGuest(_ guest: Bool) {
        view.endEditing(true)
        if guest {
            accountBeforeGuest = (profile.username ?? "", profile.domain)
            profile.username = nil
            profile.domain = nil
        } else {
            profile.username = accountBeforeGuest?.username ?? ""
            profile.domain = accountBeforeGuest?.domain
        }
        tableView.reloadSections([Section.account.rawValue], with: .automatic)
        refreshSaveButton()
    }

    // MARK: - Editing

    private func field(for row: Row) -> FormFieldCell.Configuration {
        switch row {
        case .host:
            return .init(title: String(localized: "Address", bundle: bundle), placeholder: String(localized: "Host name or IP address", bundle: bundle), text: profile.host, keyboard: .URL)
        case .port:
            return .init(title: String(localized: "Port", bundle: bundle), placeholder: String(SMBProfile.defaultPort), text: String(profile.port), keyboard: .numberPad)
        case .share:
            return .init(title: String(localized: "Share", bundle: bundle), placeholder: String(localized: "Shared folder", bundle: bundle), text: profile.share)
        case .domain:
            return .init(title: String(localized: "Domain", bundle: bundle), placeholder: String(localized: "Optional", bundle: bundle), text: profile.domain ?? "")
        case .username:
            return .init(title: String(localized: "User Name", bundle: bundle), placeholder: String(localized: "Required", bundle: bundle), text: profile.username ?? "")
        case .password:
            let stored = password == nil && isStoredPasswordPresent
            return .init(
                title: String(localized: "Password", bundle: bundle),
                placeholder: stored ? "••••••••" : String(localized: "Optional", bundle: bundle),
                text: (password ?? nil) ?? "",
                isSecure: true,
            )
        case .name:
            let hasIdentity = !profile.host.isEmpty && !profile.share.isEmpty
            return .init(title: String(localized: "Name", bundle: bundle), placeholder: hasIdentity ? profile.displayName : String(localized: "Optional", bundle: bundle), text: profile.name)
        case .chooseShare, .guest:
            preconditionFailure("not a field")
        }
    }

    private func apply(_ text: String, to row: Row) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let couldChooseShare = canChooseShare
        defer {
            if canChooseShare != couldChooseShare, let indexPath = indexPath(of: .chooseShare) {
                tableView.reloadRows(at: [indexPath], with: .none)
            }
        }
        switch row {
        case .host:
            profile.host = trimmed
            reloadNamePlaceholder()
        case .port:
            profile.port = trimmed.isEmpty ? SMBProfile.defaultPort : (Int(trimmed) ?? 0)
        case .share:
            profile.share = trimmed
            reloadNamePlaceholder()
        case .domain:
            profile.domain = trimmed.isEmpty ? nil : trimmed
        case .username:
            profile.username = trimmed
        case .password:
            password = .some(text.isEmpty ? nil : text)
            fieldCell(for: .password)?.setPlaceholder(field(for: .password).placeholder)
        case .name:
            profile.name = trimmed
        case .chooseShare, .guest:
            break
        }
        refreshSaveButton()
    }

    private func chooseShare() {
        let profile = profile
        let candidatePassword = passwordForConnecting()
        work?.cancel()
        work = Task { @MainActor [weak self] in
            guard let self, let shell = BackendScreens.shell else { return }
            do {
                let shares = try await shell.withProgress(
                    title: String(localized: "Listing Shares…", bundle: bundle),
                    message: String(localized: "Looking up shares on \(profile.host).", bundle: bundle),
                    cancellable: true,
                    from: self,
                ) { _ in try await SMBShares.list(profile: profile, password: candidatePassword) }
                guard !Task.isCancelled else { return }
                present(shareChoice(shares), animated: true)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                shell.alert(title: String(localized: "Unable to List Shares", bundle: bundle), message: shell.failureText(for: error))
            }
        }
    }

    private func shareChoice(_ shares: [String]) -> UIViewController {
        AlertViewController(
            title: .init(String(localized: "Choose Share", bundle: bundle)),
            message: .init(
                shares.isEmpty
                    ? String(localized: "This account has no listed shares. Type the share name instead.", bundle: bundle)
                    : String(localized: "Shared folders available to this account.", bundle: bundle),
            ),
        ) { [weak self] context in
            let choices = Array(shares.prefix(24))
            let cancel = {
                context.addAction(title: .init(String(localized: "Cancel", bundle: SMBBackend.bundle))) { context.dispose() }
            }
            if choices.count < 2 { cancel() }
            for share in choices {
                context.addAction(title: .init(share), attribute: .accent) {
                    context.dispose {
                        self?.profile.share = share
                        self?.tableView.reloadData()
                        self?.refreshSaveButton()
                    }
                }
            }
            if choices.count >= 2 { cancel() }
        }
    }

    private func passwordForConnecting() -> String? {
        guard !profile.isGuest else { return nil }
        if let edited = password { return edited }
        return existing.flatMap { try? module.store?.password(for: $0.profile) } ?? nil
    }

    // MARK: - Saving

    private func save() {
        view.endEditing(true)
        guard profile.validationFailure == nil else { return }
        var saving = profile
        if let existing, !existing.profile.namesSameShare(as: saving) { saving.id = UUID() }
        let candidatePassword = passwordForConnecting()
        work?.cancel()
        work = Task { @MainActor [weak self] in
            guard let self, let shell = BackendScreens.shell else { return }
            let probe = SMBFileService(profile: saving, password: candidatePassword, connectTimeout: 15, requestTimeout: 15)
            do {
                try await shell.withProgress(
                    title: String(localized: "Connecting…", bundle: bundle),
                    message: String(localized: "Connecting to \(saving.share) on \(saving.host).", bundle: bundle),
                    cancellable: true,
                    from: self,
                ) { _ in _ = try await probe.details(.root) }
                await probe.disconnect()
                guard !Task.isCancelled else { return }
                await commit(saving)
            } catch {
                await probe.disconnect()
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                offerSavingUnreached(saving, error: error)
            }
        }
    }

    private func offerSavingUnreached(_ saving: SMBProfile, error: Error) {
        let reason = BackendScreens.shell?.failureText(for: error) ?? error.localizedDescription
        let bundle = bundle
        let alert = AlertViewController(
            title: .init(String(localized: "Unable to Connect", bundle: bundle)),
            message: .init(String(localized: "\(reason)\n\nSave the share anyway? It can be opened later when the server is reachable.", bundle: bundle)),
        ) { [weak self] context in
            context.addAction(title: .init(String(localized: "Cancel", bundle: bundle))) { context.dispose() }
            context.addAction(title: .init(String(localized: "Save Anyway", bundle: bundle)), attribute: .accent) {
                context.dispose { Task { @MainActor in await self?.commit(saving) } }
            }
        }
        present(alert, animated: true)
    }

    private func passwordToStore(for saving: SMBProfile) -> String?? {
        if saving.isGuest { return .some(nil) }
        if let existing, existing.profile.id != saving.id, password == nil {
            return .some(try? module.store?.password(for: existing.profile) ?? nil)
        }
        return password
    }

    private func commit(_ saving: SMBProfile) async {
        do {
            let backend = try await module.save(saving, password: passwordToStore(for: saving), replacing: existing)
            let opens = existing == nil
            dismiss(animated: true) {
                guard opens else { return }
                BackendScreens.shell?.open(.root(of: backend.id))
            }
        } catch {
            BackendScreens.shell?.alert(
                title: String(localized: "Unable to Save Share", bundle: bundle),
                message: BackendScreens.shell?.failureText(for: error) ?? error.localizedDescription,
            )
        }
    }
}
