import UIKit

final class TitledTableDataSource<Section: Hashable, Item: Hashable>: UITableViewDiffableDataSource<Section, Item> {
    var header: ((Section) -> String?)?
    var footer: ((Section) -> String?)?

    override func tableView(_: UITableView, titleForHeaderInSection index: Int) -> String? {
        sectionIdentifier(for: index).flatMap { header?($0) }
    }

    override func tableView(_: UITableView, titleForFooterInSection index: Int) -> String? {
        sectionIdentifier(for: index).flatMap { footer?($0) }
    }
}
