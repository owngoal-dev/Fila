import FilaBackendKit
import FilaBackendUI
import SnapKit
import Then
import UIKit

final class TabSwitcherViewController: UIViewController {
    static let cardCornerRadius = FilaUI.Spacing.large
    static let thumbnailAspect: CGFloat = 0.85
    static let thumbnailPageWidth: CGFloat = 440
    static let thumbnailRenderWidth: CGFloat = 320

    private weak var content: TabContainerViewController?
    private let store: BrowserTabStore
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, UUID>!
    private var deferred: UUID?
    private var entering: Set<UUID> = []
    private var reorderOffset: CGPoint = .zero

    private var currentTabID: UUID? { content?.installedTabID ?? store.currentID }

    init(content: TabContainerViewController, deferring: UUID? = nil) {
        self.content = content
        store = content.store
        deferred = deferring
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Tabs")
        navigationItem.largeTitleDisplayMode = .never
        buildBars()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: Self.makeLayout()).then {
            $0.backgroundColor = .clear
            $0.delegate = self
            $0.alwaysBounceVertical = true
        }
        view.addSubview(collectionView)
        collectionView.snp.makeConstraints {
            $0.top.bottom.equalToSuperview()
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
        buildDataSource()
        apply(animated: false)
        collectionView.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(reorder(_:))))
        NotificationCenter.default.addObserver(self, selector: #selector(tabsChanged), name: .filaTabsChanged, object: store)
    }

    private static func makeLayout() -> UICollectionViewLayout {
        TabGridLayout { _, environment in
            let inset = FilaUI.Spacing.large, spacing = FilaUI.Spacing.medium
            let width = max(1, environment.container.effectiveContentSize.width - 2 * inset)
            let minimum: CGFloat = environment.traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 280 : 160
            let columns = max(1, Int((width + spacing) / (minimum + spacing)))
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(230))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: size, subitem: NSCollectionLayoutItem(layoutSize: size), count: columns)
            group.interItemSpacing = .fixed(spacing)
            return NSCollectionLayoutSection(group: group).then {
                $0.interGroupSpacing = spacing
                $0.contentInsets = .init(top: inset, leading: inset, bottom: inset, trailing: inset)
            }
        }
    }

    private func buildDataSource() {
        let card = UICollectionView.CellRegistration<TabCardCell, UUID> { [weak self] cell, _, id in
            guard let self, let tab = store.tabs.first(where: { $0.id == id }) else { return }
            let preview = content?.preview(for: tab)
            cell.configure(title: preview?.title ?? tab.title, path: tab.path, image: preview?.image, current: id == currentTabID) { [weak self] in
                self?.shell?.closeTab(id)
            }
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
            $0.dequeueConfiguredReusableCell(using: card, for: $1, item: $2)
        }
        dataSource.reorderingHandlers.canReorderItem = { _ in true }
        dataSource.reorderingHandlers.didReorder = { [store] in store.reorder(to: $0.finalSnapshot.itemIdentifiers) }
    }

    private func buildBars() {
        let closeAll = UIAction(title: String(localized: "Close All"), attributes: .destructive) { [weak self] _ in
            self?.shell?.closeAllTabs()
        }
        let closeAllButton = UIBarButtonItem.icon(systemName: "trash", title: String(localized: "Close All"), menu: UIMenu(children: [closeAll]))
        closeAllButton.tintColor = .systemRed
        navigationItem.leftBarButtonItem = closeAllButton
        navigationItem.rightBarButtonItem = UIBarButtonItem.icon(
            systemName: "plus",
            title: String(localized: "New Tab"),
            menu: UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] in $0(self?.newTabMenuElements() ?? []) },
            ]),
        ) { [weak self] in
            self?.shell?.openInNewTab(AppPreferences.shared.launchDirectory)
        }
    }

    private func newTabMenuElements() -> [UIMenuElement] {
        let destinations = FilaMenu.sidebar(attributes: store.isFull ? .disabled : []) { [weak self] in
            self?.shell?.openInNewTab($0)
        } openLocation: { [weak self] in
            self?.shell?.openInNewTab(location: $0)
        }
        guard FileSession.shared.hello?.backend != .local(reach: .container) else { return destinations }
        let path = UIAction(title: String(localized: "Go to Path…")) { [weak self] _ in
            guard let self else { return }
            promptForPath(initial: AppPreferences.shared.launchDirectory) { self.shell?.openInNewTab($0) }
        }
        return destinations + FilaMenu.groups([path])
    }

    static func thumbnailRegion(in bounds: CGRect, direction: UIUserInterfaceLayoutDirection) -> CGRect {
        var width = min(bounds.width, thumbnailPageWidth)
        var height = width * thumbnailAspect
        if height > bounds.height {
            height = bounds.height
            width = height / thumbnailAspect
        }
        return CGRect(x: direction == .rightToLeft ? bounds.maxX - width : bounds.minX, y: bounds.minY, width: width, height: height)
    }

    func cardFrame(for id: UUID, in target: UIView, scrollingIntoView: Bool) -> CGRect? {
        loadViewIfNeeded()
        view.layoutIfNeeded()
        guard let indexPath = dataSource.indexPath(for: id),
              let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return nil }
        var visible = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        if scrollingIntoView, !visible.contains(frame) {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
            visible = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        }
        guard visible.intersects(frame),
              let cell = collectionView.cellForItem(at: indexPath) as? TabCardCell else { return nil }
        cell.layoutIfNeeded()
        return cell.convert(cell.previewFrame, to: target)
    }

    @objc private func tabsChanged() { apply(animated: true) }

    func revealDeferred() {
        deferred = nil
        apply(animated: true)
    }

    private func apply(animated: Bool) {
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        snapshot.appendItems(store.tabs.map(\.id).filter { $0 != deferred })
        let existing = Set(dataSource.snapshot().itemIdentifiers)
        let arriving = Set(snapshot.itemIdentifiers)
        let current = currentTabID
        for cell in collectionView.visibleCells {
            guard let indexPath = collectionView.indexPath(for: cell),
                  let id = dataSource.itemIdentifier(for: indexPath), arriving.contains(id) else { continue }
            (cell as? TabCardCell)?.setCurrent(id == current)
        }
        if animated, !UIAccessibility.isReduceMotionEnabled {
            entering.formUnion(arriving.subtracting(existing))
            for id in existing.subtracting(arriving) {
                if let indexPath = dataSource.indexPath(for: id) {
                    (collectionView.cellForItem(at: indexPath) as? TabCardCell)?.veil(true)
                }
            }
        }
        dataSource.apply(snapshot, animatingDifferences: animated)
    }

    @objc private func reorder(_ gesture: UILongPressGestureRecognizer) {
        let touch = gesture.location(in: collectionView)
        switch gesture.state {
        case .began:
            if let indexPath = collectionView.indexPathForItem(at: touch) {
                if let center = collectionView.layoutAttributesForItem(at: indexPath)?.center {
                    reorderOffset = CGPoint(x: center.x - touch.x, y: center.y - touch.y)
                } else {
                    reorderOffset = .zero
                }
                collectionView.beginInteractiveMovementForItem(at: indexPath)
            }
        case .changed:
            collectionView.updateInteractiveMovementTargetPosition(
                CGPoint(x: touch.x + reorderOffset.x, y: touch.y + reorderOffset.y),
            )
        case .ended:
            reorderOffset = .zero
            collectionView.endInteractiveMovement()
        default:
            reorderOffset = .zero
            collectionView.cancelInteractiveMovement()
        }
    }
}

extension TabSwitcherViewController: UICollectionViewDelegate {
    func collectionView(_: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        if let id = dataSource.itemIdentifier(for: indexPath) { shell?.selectTab(id) }
    }

    func collectionView(_: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let id = dataSource.itemIdentifier(for: indexPath), entering.remove(id) != nil {
            (cell as? TabCardCell)?.veil(false)
        }
    }
}

private final class TabGridLayout: UICollectionViewCompositionalLayout {
    private var inserted: Set<IndexPath> = []
    private var deleted: Set<IndexPath> = []

    override func prepare(forCollectionViewUpdates updateItems: [UICollectionViewUpdateItem]) {
        super.prepare(forCollectionViewUpdates: updateItems)
        for update in updateItems {
            switch update.updateAction {
            case .insert: update.indexPathAfterUpdate.map { _ = inserted.insert($0) }
            case .delete: update.indexPathBeforeUpdate.map { _ = deleted.insert($0) }
            default: break
            }
        }
    }

    override func finalizeCollectionViewUpdates() {
        super.finalizeCollectionViewUpdates()
        inserted = []
        deleted = []
    }

    override func initialLayoutAttributesForAppearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = super.initialLayoutAttributesForAppearingItem(at: itemIndexPath)
        if inserted.contains(itemIndexPath) { Self.recede(attributes) }
        return attributes
    }

    override func finalLayoutAttributesForDisappearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath)
        if deleted.contains(itemIndexPath) { Self.recede(attributes) }
        return attributes
    }

    private static func recede(_ attributes: UICollectionViewLayoutAttributes?) {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        attributes?.transform = CGAffineTransform(scaleX: 0.95, y: 0.95)
        attributes?.alpha = 0
    }
}

private final class TabCardCell: UICollectionViewCell {
    private let titleLabel = UILabel()
    private let imageView = UIImageView()
    private let closeButton = UIButton(type: .system)
    private var onClose: (() -> Void)?

    var previewFrame: CGRect { imageView.convert(imageView.bounds, to: self) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemGroupedBackground
        contentView.layer.cornerRadius = TabSwitcherViewController.cardCornerRadius
        contentView.clipsToBounds = true

        titleLabel.do {
            $0.font = .preferredFont(forTextStyle: .headline)
            $0.adjustsFontForContentSizeCategory = true
            $0.lineBreakMode = .byTruncatingMiddle
        }
        closeButton.do {
            $0.setImage(UIImage(systemName: "xmark"), for: .normal)
            $0.setPreferredSymbolConfiguration(.init(textStyle: .headline), forImageIn: .normal)
            $0.tintColor = .secondaryLabel
            $0.addTarget(self, action: #selector(close), for: .touchUpInside)
        }
        let header = UIStackView(arrangedSubviews: [titleLabel, closeButton]).then {
            $0.alignment = .center
            $0.spacing = FilaUI.Spacing.compact
            $0.isLayoutMarginsRelativeArrangement = true
            $0.directionalLayoutMargins = .init(
                top: FilaUI.Spacing.small,
                leading: FilaUI.Spacing.medium,
                bottom: FilaUI.Spacing.small,
                trailing: FilaUI.Spacing.compact,
            )
        }
        imageView.do {
            $0.backgroundColor = .tertiarySystemGroupedBackground
            $0.tintColor = .tertiaryLabel
            $0.clipsToBounds = true
        }
        let stack = UIStackView(arrangedSubviews: [header, imageView]).then { $0.axis = .vertical }
        contentView.addSubview(stack)
        stack.snp.makeConstraints { $0.edges.equalToSuperview() }
        imageView.snp.makeConstraints { $0.height.equalTo(imageView.snp.width).multipliedBy(TabSwitcherViewController.thumbnailAspect) }
        closeButton.snp.makeConstraints { $0.size.equalTo(FilaUI.minimumTapTarget) }
        isAccessibilityElement = true
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Close Tab")) { [weak self] _ in
                self?.onClose?()
                return true
            },
        ]
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    func configure(title: String, path: String, image: UIImage?, current: Bool, onClose: @escaping () -> Void) {
        titleLabel.text = title
        imageView.image = image ?? FilePresentation.image(for: .artwork("folder"))
        imageView.contentMode = image == nil ? .center : .scaleAspectFill
        self.onClose = onClose
        accessibilityLabel = title + ", " + path
        setCurrent(current)
    }

    func setCurrent(_ current: Bool) {
        accessibilityValue = current ? String(localized: "Current Tab") : nil
        accessibilityTraits = current ? [.button, .selected] : [.button]
        updateBorder()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateBorder()
    }

    private func updateBorder() {
        let current = accessibilityTraits.contains(.selected)
        contentView.layer.borderWidth = current ? 2 : 1
        contentView.layer.borderColor = (current ? tintColor : UIColor.separator).resolvedColor(with: traitCollection).cgColor
    }

    @objc private func close() { onClose?() }

    private lazy var veilView = UIVisualEffectView(effect: nil).then {
        $0.isUserInteractionEnabled = false
        $0.isHidden = true
        contentView.addSubview($0)
        $0.snp.makeConstraints { $0.edges.equalToSuperview() }
    }

    func veil(_ leaving: Bool) {
        let blur = UIBlurEffect(style: .systemThinMaterial)
        veilView.layer.removeAllAnimations()
        veilView.isHidden = false
        veilView.effect = leaving ? nil : blur
        UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.veilView.effect = leaving ? blur : nil
        } completion: { _ in
            if !leaving, self.veilView.effect == nil { self.veilView.isHidden = true }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        veilView.layer.removeAllAnimations()
        veilView.effect = nil
        veilView.isHidden = true
    }
}
