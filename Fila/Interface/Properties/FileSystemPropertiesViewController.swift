import FilaBackendUI
import FilaProtocol
import SnapKit
import UIKit

final class FileSystemPropertiesViewController: UITableViewController {
    private enum Row: CaseIterable {
        case path, mountedOn, format, permissions, owner, size, used, available
        var isWrapping: Bool { self == .path || self == .mountedOn }
    }

    private let volume: VolumeInfo
    private let openMountPoint: ((String) -> Void)?

    init(volume: VolumeInfo, openMountPoint: ((String) -> Void)? = nil) {
        self.volume = volume
        self.openMountPoint = openMountPoint
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Filesystem")
        navigationItem.backButtonDisplayMode = .minimal
        tableView.contentInset.bottom = FilaUI.Spacing.settingsTail
        installModalDoneButton()
    }

    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { Row.allCases.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "fact")
            ?? UITableViewCell(style: .value1, reuseIdentifier: "fact")
        let row = Row.allCases[indexPath.row]
        let leads = row == .mountedOn && openMountPoint != nil
        cell.selectionStyle = leads ? .default : .none
        cell.accessoryType = leads ? .disclosureIndicator : .none
        var content = UIListContentConfiguration.valueCell()
        (content.text, content.secondaryText) = fact(for: row)
        content.prefersSideBySideTextAndSecondaryText = !row.isWrapping
        content.secondaryTextProperties.numberOfLines = row.isWrapping ? 0 : 1
        if row.isWrapping {
            content.secondaryTextProperties.font = FilaUI.Font.monospacedValue
            content.secondaryTextProperties.lineBreakMode = .byCharWrapping
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard Row.allCases[indexPath.row] == .mountedOn, let openMountPoint else { return }
        let path = volume.mountPoint
        dismiss(animated: true) { openMountPoint(path) }
    }

    private func fact(for row: Row) -> (String, String) {
        switch row {
        case .path: (String(localized: "File System Path"), volume.deviceName)
        case .mountedOn: (String(localized: "Mounted On"), volume.mountPoint)
        case .format: (String(localized: "Format"), volume.filesystemType.uppercased())
        case .permissions: (String(localized: "Permissions"), volume.isReadOnly ? String(localized: "Read Only") : String(localized: "Read-Write"))
        case .owner: (String(localized: "Owner UID"), String(volume.ownerUID))
        case .size: (String(localized: "Size"), FilePresentation.byteLabel(volume.totalByteCount))
        case .used: (String(localized: "Used"), FilePresentation.byteLabel(volume.totalByteCount - volume.availableByteCount))
        case .available: (String(localized: "Available"), FilePresentation.byteLabel(volume.availableByteCount))
        }
    }
}
