import Combine
import FilaBackendUI
import SnapKit
import Then
import UIKit

final class TransfersViewController: UIViewController {
    private enum Section: Int { case running, settled }

    private let center: OperationCenter
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, UUID>!
    private var observation: AnyCancellable?
    private lazy var clearItem = UIBarButtonItem(
        image: UIImage(named: "broom"),
        primaryAction: UIAction { [weak self] _ in self?.center.clearFinished() },
    ).then { $0.accessibilityLabel = String(localized: "Clear") }

    init(center: OperationCenter) {
        self.center = center
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Tasks")
        clearItem.isEnabled = center.operations.contains { !$0.isRunning }
        navigationItem.rightBarButtonItem = clearItem
    }

    convenience init() { self.init(center: FileSession.shared.operations) }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        collectionView = makeInsetGroupedList(delegate: self)
        buildDataSource()
        apply()
        // receive(on:) hops past @Published's willSet so center.operations reflects the new array.
        observation = center.$operations.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.apply() }
    }

    private func buildDataSource() {
        let cell = UICollectionView.CellRegistration<TransferCell, UUID> { [weak self] cell, _, id in
            guard let self, let operation = center.operations.first(where: { $0.id == id }) else { return }
            cell.configure(operation)
            cell.onCancel = { [weak self] in
                guard let self, let current = center.operations.first(where: { $0.id == id }) else { return }
                center.cancel(current)
            }
            cell.onUndo = { [weak self] in
                guard let self, let current = center.operations.first(where: { $0.id == id }) else { return }
                center.undo(current)
            }
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collection, indexPath, id in
            collection.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
        }
        dataSource.installGroupedHeadersAndFooters(
            header: { section, view in
                var content = UIListContentConfiguration.groupedHeader()
                content.text = section == .running ? String(localized: "In Progress") : String(localized: "Recent")
                view.contentConfiguration = content
                view.accessibilityTraits = .header
            },
            footer: { section, view in
                var content = UIListContentConfiguration.groupedFooter()
                if section == .running {
                    content.text = FileSession.shared.hello?.isPrivileged == true
                        ? String(localized: "Copy, move, and archive tasks continue in the background even if you close Fila.")
                        : String(localized: "Tasks stop if you close Fila.")
                } else {
                    content.text = nil
                }
                view.contentConfiguration = content
            },
        )
    }

    private func apply() {
        let running = center.operations.filter(\.isRunning).map(\.id)
        let settled = center.operations.filter { !$0.isRunning }.map(\.id)
        clearItem.isEnabled = !settled.isEmpty

        var snapshot = NSDiffableDataSourceSnapshot<Section, UUID>()
        if !running.isEmpty { snapshot.appendSections([.running]); snapshot.appendItems(running, toSection: .running) }
        if !settled.isEmpty { snapshot.appendSections([.settled]); snapshot.appendItems(settled, toSection: .settled) }

        dataSource.apply(snapshot, animatingDifferences: true)
        if !snapshot.itemIdentifiers.isEmpty {
            var reconfigured = snapshot
            reconfigured.reconfigureItems(snapshot.itemIdentifiers)
            dataSource.apply(reconfigured, animatingDifferences: false)
        }

        collectionView.showStatus(center.operations.isEmpty ? .message(
            symbol: "tray.and.arrow.down.fill",
            title: String(localized: "No Tasks"),
            detail: String(localized: "Copy, move, delete, and other tasks appear here."),
        ) : nil)
    }

    static func presentAsSheet() {
        TopPresenter.whenReady { top in
            if let navigation = top as? UINavigationController,
               navigation.viewControllers.contains(where: { $0 is TransfersViewController }) { return }
            let controller = TransfersViewController()
            let navigation = UINavigationController(rootViewController: controller)
            let close = UIBarButtonItem(
                image: UIImage(systemName: "xmark"),
                primaryAction: UIAction { [weak navigation] _ in navigation?.dismiss(animated: true) },
            )
            close.accessibilityLabel = String(localized: "Close")
            controller.navigationItem.leftBarButtonItem = close
            top.presentAsSheet(navigation, detents: [.medium(), .large()])
        }
    }
}

extension TransfersViewController: UICollectionViewDelegate {
    func collectionView(_: UICollectionView, shouldSelectItemAt _: IndexPath) -> Bool { false }
}
