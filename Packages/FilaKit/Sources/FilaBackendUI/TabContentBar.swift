#if canImport(UIKit)
    import SnapKit
    import Then
    import UIKit

    @MainActor
    public final class TabContentBar {
        public let searchItem: UIBarButtonItem
        public let pathBar = PathBarView()
        let pathBarItem: UIBarButtonItem
        var pathBarWidth: Constraint?
        public let tabsItem: UIBarButtonItem
        let leadingSpace = UIBarButtonItem.flexibleSpace()
        let trailingSpace = UIBarButtonItem.flexibleSpace()
        public private(set) weak var current: TabContentViewController?

        public init(showTabs: @escaping () -> Void) {
            searchItem = UIBarButtonItem(systemItem: .search).then {
                if #available(iOS 26.0, *) { $0.identifier = "search"; $0.sharesBackground = false }
            }
            tabsItem = UIBarButtonItem(image: UIImage(systemName: "square.on.square"), primaryAction: UIAction { _ in showTabs() }).then {
                $0.accessibilityLabel = String(localized: "Tabs", bundle: .module)
                $0.title = String(localized: "Tabs", bundle: .module)
                $0.accessibilityIdentifier = "fila.tabs"
                if #available(iOS 26.0, *) { $0.identifier = "tabs"; $0.sharesBackground = false }
            }
            pathBarItem = UIBarButtonItem(customView: pathBar).then {
                if #available(iOS 26.0, *) { $0.identifier = "path"; $0.sharesBackground = false }
            }
            pathBar.snp.makeConstraints { make in
                pathBarWidth = make.width.equalTo(FilaUI.minimumTapTarget).constraint
                make.height.equalTo(FilaUI.minimumTapTarget)
            }
            searchItem.primaryAction = UIAction { [weak self] _ in self?.current?.search() }
            pathBar.onSelect = { [weak self] crumb in self?.current?.selectDecorationCrumb(crumb) }
        }

        func adopt(_ page: TabContentViewController) {
            current = page
            pathBar.currentMenu = page.currentCrumbMenu
            pathBar.currentLongPressMenu = page.currentCrumbLongPressMenu
            pathBar.setCrumbs(page.crumbs)
        }
    }
#endif
