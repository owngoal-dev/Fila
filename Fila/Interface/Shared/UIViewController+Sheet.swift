import FilaBackendUI
import SnapKit
import Then
import UIKit

extension UIViewController {
    func presentAsSheet(_ viewController: UIViewController, detents: [UISheetPresentationController.Detent] = [.large()]) {
        viewController.modalPresentationStyle = .formSheet
        // Check window's size class: a compact sidebar/sheet on iPad still uses iPad form sheets.
        let window = viewIfLoaded?.window?.traitCollection ?? traitCollection
        if window.horizontalSizeClass == .compact {
            viewController.sheetPresentationController?.do {
                $0.detents = detents
                $0.prefersGrabberVisible = true
                $0.prefersScrollingExpandsWhenScrolledToEdge = true
                $0.prefersEdgeAttachedInCompactHeight = true
                $0.widthFollowsPreferredContentSizeWhenEdgeAttached = true
            }
        } else {
            viewController.preferredContentSize = FilaUI.formSheetSize
        }
        present(viewController, animated: true)
    }

    func installModalDoneButton() {
        navigationItem.backButtonDisplayMode = .minimal
        guard presentingViewController != nil,
              navigationController == nil || navigationController?.viewControllers.first === self else { return }
        let close = UIBarButtonItem(
            image: UIImage(systemName: "xmark"),
            primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) },
        )
        close.accessibilityLabel = String(localized: "Close")
        navigationItem.leftBarButtonItem = close
    }

    func makeInsetGroupedList(delegate: UICollectionViewDelegate, bottomInset: CGFloat = 0) -> UICollectionView {
        let config = UICollectionLayoutListConfiguration(appearance: .insetGrouped).with {
            $0.headerMode = .supplementary
            $0.footerMode = .supplementary
        }
        let collection = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: config))
        collection.delegate = delegate
        collection.contentInset.bottom = bottomInset
        view.addSubview(collection)
        collection.snp.makeConstraints { $0.edges.equalToSuperview() }
        return collection
    }
}

extension UICollectionViewDiffableDataSource {
    @MainActor
    func installGroupedHeadersAndFooters(
        header: @escaping @MainActor (SectionIdentifierType?, UICollectionViewListCell) -> Void,
        footer: @escaping @MainActor (SectionIdentifierType?, UICollectionViewListCell) -> Void,
    ) {
        let headerReg = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader,
        ) { [weak self] view, _, indexPath in
            header(self?.sectionIdentifier(for: indexPath.section), view)
        }
        let footerReg = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter,
        ) { [weak self] view, _, indexPath in
            footer(self?.sectionIdentifier(for: indexPath.section), view)
        }
        supplementaryViewProvider = { collection, kind, indexPath in
            let reg = kind == UICollectionView.elementKindSectionHeader ? headerReg : footerReg
            return collection.dequeueConfiguredReusableSupplementary(using: reg, for: indexPath)
        }
    }
}

extension UISwitch {
    static func filaToggle(
        isOn: Bool,
        isEnabled: Bool = true,
        label: String?,
        onChange: @escaping @MainActor (Bool) -> Void,
    ) -> UISwitch {
        let toggle = UISwitch()
        toggle.isOn = isOn
        toggle.isEnabled = isEnabled
        toggle.accessibilityLabel = label
        toggle.addAction(UIAction { [weak toggle] _ in
            guard let toggle else { return }
            onChange(toggle.isOn)
        }, for: .valueChanged)
        return toggle
    }
}
