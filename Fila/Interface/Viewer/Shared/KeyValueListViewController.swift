import FilaBackendUI
import Then
import UIKit

final class KeyValueListViewController: TabContentTableViewController {
    private struct Entry: Hashable {
        let index: Int
        let label: String
        let value: String
    }

    private let entries: [Entry]
    private var source: UITableViewDiffableDataSource<Int, Entry>!

    init(title: String, rows: [(String, String)]) {
        entries = rows.enumerated().map { Entry(index: $0.offset, label: $0.element.0, value: $0.element.1) }
        super.init(style: .insetGrouped)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        var snapshot = source.snapshot()
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        source.apply(snapshot, animatingDifferences: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        installModalDoneButton()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Row")
        source = UITableViewDiffableDataSource(tableView: tableView) { table, indexPath, entry in
            table.dequeueReusableCell(withIdentifier: "Row", for: indexPath).then {
                if entry.label.isEmpty {
                    $0.contentConfiguration = UIListContentConfiguration.cell().with {
                        $0.text = entry.value
                        $0.textProperties.font = FilaUI.Font.monospacedBody
                        $0.textProperties.numberOfLines = 0
                        $0.textProperties.lineBreakMode = .byCharWrapping
                    }
                } else {
                    $0.contentConfiguration = UIListContentConfiguration.subtitleCell().with {
                        $0.text = entry.label
                        $0.secondaryText = entry.value
                        $0.textProperties.font = .preferredFont(forTextStyle: .body)
                        $0.textProperties.numberOfLines = 0
                        $0.secondaryTextProperties.font = UIFontMetrics(forTextStyle: .subheadline)
                            .scaledFont(for: .monospacedSystemFont(ofSize: FilaUI.Font.monospacedBodySize, weight: .regular))
                        $0.secondaryTextProperties.numberOfLines = 0
                        $0.secondaryTextProperties.lineBreakMode = .byCharWrapping
                    }
                }
                $0.selectionStyle = .none
            }
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Entry>()
        snapshot.appendSections([0])
        snapshot.appendItems(entries)
        source.applySnapshotUsingReloadData(snapshot)
    }

    func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        source.itemIdentifier(for: indexPath).map { copyContextMenu($0.value) }
    }
}
