import FilaBackendUI
import UIKit

final class FileFlagsEditorViewController: TabContentTableViewController {
    static let flags: [(label: String, mask: UInt32)] = [
        (String(localized: "Locked (uchg)"), UInt32(UF_IMMUTABLE)),
        (String(localized: "Append Only (uappnd)"), UInt32(UF_APPEND)),
        (String(localized: "Hidden (hidden)"), UInt32(UF_HIDDEN)),
        (String(localized: "No Dump (nodump)"), UInt32(UF_NODUMP)),
    ]

    private var flags: UInt32
    private let apply: (UInt32) -> Void

    init(flags: UInt32, apply: @escaping (UInt32) -> Void) {
        self.flags = flags
        self.apply = apply
        super.init(style: .insetGrouped)
        title = String(localized: "Flags")
        trailingNavigationItems = [UIBarButtonItem(image: UIImage(systemName: "checkmark"), primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            // `self.` avoids capturing the init parameters.
            self.apply(self.flags)
            navigationController?.popViewController(animated: true)
        })]
        navigationItem.rightBarButtonItem?.accessibilityLabel = String(localized: "Apply")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tableView.reloadWithAnimation()
    }

    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { Self.flags.count }

    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let flag = Self.flags[indexPath.row]
        var content = UIListContentConfiguration.cell()
        content.text = flag.label
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.accessoryView = UISwitch.filaToggle(isOn: flags & flag.mask != 0, label: flag.label) { [weak self] isOn in
            guard let self else { return }
            flags = isOn ? flags | flag.mask : flags & ~flag.mask
        }
        return cell
    }
}
