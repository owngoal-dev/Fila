#if canImport(UIKit)
    import FilaBackendKit
    import SnapKit
    import Then
    import UIKit

    open class TabContentViewController: UIViewController {
        public var trailingNavigationItems: [UIBarButtonItem] = [] {
            didSet {
                guard (navigationItem.rightBarButtonItems ?? []) != trailingNavigationItems else { return }
                navigationItem.rightBarButtonItems = trailingNavigationItems.isEmpty ? nil : trailingNavigationItems
            }
        }

        public var wantsSearchButton = false { didSet { applyToolbar(animated: false) } }
        open func search() {}

        private var searchPlacementItem: UIBarButtonItem? { didSet { applyToolbar(animated: false) } }
        public var decorationSource: (any TabContentDecorationSource)? { didSet { reloadDecoration() } }
        public private(set) var crumbs: [PathBarView.Crumb] = []
        open var currentCrumbMenu: UIMenu? { nil }
        open var currentCrumbLongPressMenu: UIMenu? { nil }

        public var bar: TabContentBar? {
            didSet {
                reloadDecoration()
                applyToolbar(animated: false)
            }
        }

        public var pathBar: PathBarView { bar?.pathBar ?? ownPathBar }
        public private(set) var toolbarOverride: [UIBarButtonItem]?

        private lazy var ownSearchItem = UIBarButtonItem(systemItem: .search, primaryAction: UIAction { [weak self] _ in self?.search() })

        private lazy var ownPathBar = PathBarView().then {
            $0.onSelect = { [weak self] crumb in self?.selectDecorationCrumb(crumb) }
            $0.currentMenu = currentCrumbMenu
            $0.currentLongPressMenu = currentCrumbLongPressMenu
        }

        private lazy var ownPathBarItem: UIBarButtonItem = {
            ownPathBar.snp.makeConstraints { make in
                ownPathBarWidth = make.width.equalTo(FilaUI.minimumTapTarget).constraint
                make.height.equalTo(FilaUI.minimumTapTarget)
            }
            return UIBarButtonItem(customView: ownPathBar)
        }()

        private var ownPathBarWidth: Constraint?
        private let ownLeadingSpace = UIBarButtonItem.flexibleSpace()
        private let ownTrailingSpace = UIBarButtonItem.flexibleSpace()

        override public init(nibName: String?, bundle: Bundle?) {
            super.init(nibName: nibName, bundle: bundle)
            navigationItem.largeTitleDisplayMode = .never
            navigationItem.backButtonDisplayMode = .minimal
        }

        @available(*, unavailable)
        public required init?(coder _: NSCoder) { fatalError("not supported") }

        // MARK: - Slots

        public static func actionsItem(menu: UIMenu?) -> UIBarButtonItem {
            UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: menu).then {
                $0.accessibilityLabel = String(localized: "More", bundle: .module)
                $0.title = String(localized: "More", bundle: .module)
            }
        }

        public final func makeClipboardItem(paste: @escaping @MainActor (TransferMode) -> Void) -> UIBarButtonItem {
            let menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
                guard let self, let shell = BackendScreens.shell, let clipboard = shell.clipboard else { return done([]) }
                let busy: UIMenuElement.Attributes = clipboard.isPasting ? .disabled : []
                let copy = UIAction(title: String(localized: "Copy Here", bundle: .module), image: UIImage(systemName: "doc.on.doc"), attributes: busy) { _ in paste(.copy) }
                let move = UIAction(title: String(localized: "Move Here", bundle: .module), image: UIImage(systemName: "scissors"), attributes: busy) { _ in paste(.move) }
                done([
                    UIMenu(title: String(localized: "\(clipboard.count) items", bundle: .module), options: .displayInline, children: clipboard.isCut ? [move, copy] : [copy, move]),
                    UIMenu(options: .displayInline, children: [
                        UIAction(title: String(localized: "Show Clipboard", bundle: .module), image: UIImage(systemName: "list.bullet")) { [weak self] _ in
                            guard let self else { return }
                            shell.presentClipboard(from: self)
                        },
                        UIAction(title: String(localized: "Clear Clipboard", bundle: .module), image: UIImage(systemName: "xmark.circle"), attributes: .destructive) { _ in
                            shell.clearClipboard()
                        },
                    ]),
                ])
            }])
            return UIBarButtonItem(image: UIImage(systemName: "doc.on.clipboard"), menu: menu).then {
                $0.accessibilityLabel = String(localized: "Clipboard", bundle: .module)
                $0.title = String(localized: "Clipboard", bundle: .module)
                if #available(iOS 26.0, *) {
                    $0.sharesBackground = false
                    $0.identifier = "clipboard"
                }
            }
        }

        public var settingsMenuElement: UIMenuElement {
            UIMenu(options: .displayInline, children: [
                UIAction(title: String(localized: "Settings", bundle: .module), image: UIImage(systemName: "gearshape")) { [weak self] _ in
                    guard let self else { return }
                    BackendScreens.shell?.presentSettings(from: self)
                },
            ])
        }

        public func installSearch(_ controller: UISearchController) {
            navigationItem.searchController = controller
            navigationItem.hidesSearchBarWhenScrolling = false
            if #available(iOS 26.0, *) {
                navigationItem.preferredSearchBarPlacement = .integratedButton
                searchPlacementItem = navigationItem.searchBarPlacementBarButtonItem
            }
        }

        public func setToolbarOverride(_ items: [UIBarButtonItem]?, animated: Bool) {
            toolbarOverride = items
            applyToolbar(animated: animated)
        }

        // MARK: - Decoration

        private var effectiveDecorationSource: (any TabContentDecorationSource)? {
            decorationSource ?? (self as? any TabContentDecorationSource)
        }

        public func reloadDecoration() {
            let read = effectiveDecorationSource?.decorationCrumbs(for: self) ?? []
            guard read != crumbs else { return }
            let wasShown = !crumbs.isEmpty
            crumbs = read
            if let bar {
                if bar.current === self { bar.pathBar.setCrumbs(crumbs) }
            } else {
                ownPathBar.setCrumbs(crumbs)
            }
            if wasShown != !crumbs.isEmpty { applyToolbar(animated: false) }
        }

        public func selectDecorationCrumb(_ crumb: PathBarView.Crumb) {
            effectiveDecorationSource?.tabContent(self, didSelectDecorationCrumb: crumb)
        }

        public var decorationOwner: TabContentViewController { (parent as? TabContentViewController) ?? self }

        public func pushDetail(_ screen: TabContentViewController, animated: Bool = true) {
            screen.decorationSource = DetailDecoration(parent: decorationOwner, title: screen.title ?? "")
            navigationController?.pushViewController(screen, animated: animated)
        }

        override open func viewDidLoad() {
            super.viewDidLoad()
            #if canImport(UIKit, _version: 9127.0.85)
                if #available(iOS 27.1, *) {
                    registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) { (self: TabContentViewController, _) in
                        self.view.setNeedsLayout()
                    }
                }
            #endif
        }

        override open func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            reloadDecoration()
            bar?.adopt(self)
        }

        // MARK: - Composition

        private var standardToolbarItems: [UIBarButtonItem] {
            var items: [UIBarButtonItem] = []
            if let searchPlacementItem {
                items.append(searchPlacementItem)
            } else if wantsSearchButton {
                items.append(bar?.searchItem ?? ownSearchItem)
            }
            if !crumbs.isEmpty {
                if !items.isEmpty || bar == nil { items.append(bar?.leadingSpace ?? ownLeadingSpace) }
                items.append(bar?.pathBarItem ?? ownPathBarItem)
            }
            if let bar {
                items += [bar.trailingSpace, bar.tabsItem]
            } else if !crumbs.isEmpty {
                items.append(ownTrailingSpace)
            }
            return items
        }

        private func applyToolbar(animated: Bool) {
            let items = toolbarOverride ?? standardToolbarItems
            if (toolbarItems ?? []) != items {
                setToolbarItems(items, animated: canAnimateToolbar(animated))
            }
            viewIfLoaded?.setNeedsLayout()
            syncToolbarVisibility()
        }

        private func syncToolbarVisibility() {
            guard let navigationController, navigationController.topViewController === self,
                  navigationController.transitionCoordinator == nil else { return }
            navigationController.setToolbarHidden(toolbarItems?.isEmpty ?? true, animated: false)
        }

        private func canAnimateToolbar(_ requested: Bool) -> Bool {
            if #available(iOS 26.0, *) {
                return requested && !UIAccessibility.isReduceMotionEnabled
                    && viewIfLoaded?.window != nil
                    && navigationController?.topViewController === self
                    && navigationController?.transitionCoordinator == nil
            }
            return false
        }

        private var barItemsStandVertically: Bool {
            #if canImport(UIKit, _version: 9127.0.85)
                if #available(iOS 27.1, *) { return traitCollection.verticalBarEdge != .unspecified }
            #endif
            return false
        }

        override open func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            updateCenterWidth()
        }

        override open func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            pathBar.revealCurrentComponent()
        }

        private func updateCenterWidth() {
            guard !crumbs.isEmpty else { return }
            if let bar, bar.current !== self { return }
            guard let width = bar?.pathBarWidth ?? ownPathBarWidth else { return }
            let available = view.safeAreaLayoutGuide.layoutFrame.width
            let symbolsShareBar = !barItemsStandVertically
            let hasLeading = symbolsShareBar && (searchPlacementItem != nil || wantsSearchButton)
            let hasTrailing = symbolsShareBar && bar != nil
            let reserved: CGFloat
            if #available(iOS 26.0, *) {
                // Measured iOS 26 glass toolbar geometry (hosting view does not publish layout margins).
                let margin: CGFloat = 28, button: CGFloat = 48, capsuleInset: CGFloat = 5
                reserved = 2 * capsuleInset + 2 * margin
                    + (hasLeading ? button + margin : 0) + (hasTrailing ? button + margin : 0)
            } else {
                let slot = FilaUI.minimumTapTarget + FilaUI.Spacing.large + FilaUI.Spacing.small
                reserved = 2 * FilaUI.Spacing.large + (hasLeading ? slot : 0) + (hasTrailing ? slot : 0)
            }
            let target = max(FilaUI.minimumTapTarget, available - reserved)
            let current = width.layoutConstraints.first?.constant ?? 0
            guard abs(current - target) > 0.5 else { return }
            let barView = pathBar.superview
            guard current > FilaUI.minimumTapTarget, pathBar.window != nil, let barView,
                  !UIAccessibility.isReduceMotionEnabled else {
                width.update(offset: target)
                return
            }
            barView.layoutIfNeeded()
            width.update(offset: target)
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
                barView.layoutIfNeeded()
            }
        }
    }
#endif
