import FilaBackendKit
import FilaBackendUI
import Then
import UIKit

final class RootSplitViewController: UISplitViewController {
    let sidebar = SidebarViewController()
    let tabs: BrowserTabStore
    let content: TabContainerViewController
    private let wideContent = UIViewController()
    private let compactContent = UIViewController()

    private let sidebarToggles = NSMapTable<UIViewController, UIBarButtonItem>.weakToStrongObjects()
    private let navigationBacks = NSMapTable<UIViewController, UIBarButtonItem>.weakToStrongObjects()
    private lazy var columnToggle = makeSidebarToggle()
    private var announcedDisplayMode: UISplitViewController.DisplayMode?
    private var animateToggleTransfer = false
    var pendingFileImports: [URL] = []
    var pendingFileImportTask: Task<Void, Never>?

    init(sessionIdentifier: String) {
        tabs = BrowserTabStore(sessionIdentifier: sessionIdentifier)
        content = TabContainerViewController(store: tabs)
        super.init(style: .doubleColumn)
        content.owner = self
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        _ = BackendComposition.sidebar
        delegate = self
        displayModeButtonVisibility = .never
        preferredDisplayMode = .oneBesideSecondary
        preferredSplitBehavior = .tile
        setViewController(UINavigationController(rootViewController: sidebar), for: .primary)
        for (column, root) in [(Column.secondary, wideContent), (Column.compact, compactContent)] {
            let nav = UINavigationController(rootViewController: root)
            nav.setNavigationBarHidden(true, animated: false)
            setViewController(nav, for: column)
        }
        Task { await FileSession.shared.ready() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncContentColumn()
    }

    private func syncContentColumn() {
        content.move(to: isCollapsed ? compactContent : wideContent)
        if content.navigation == nil { content.showCurrentTab() }
        content.refreshSidebarButton()
    }

    private func cachedItem(
        in table: NSMapTable<UIViewController, UIBarButtonItem>,
        for controller: UIViewController,
        make: () -> UIBarButtonItem,
    ) -> UIBarButtonItem {
        if let item = table.object(forKey: controller) { return item }
        let item = make()
        table.setObject(item, forKey: controller)
        return item
    }

    private func makeBarItem(systemName: String, title: String, id: String, action: @escaping () -> Void) -> UIBarButtonItem {
        UIBarButtonItem.icon(systemName: systemName, title: title, action: action).then {
            if #available(iOS 26.0, *) {
                $0.identifier = id
                $0.sharesBackground = false
            }
        }
    }

    private func makeSidebarToggle() -> UIBarButtonItem {
        makeBarItem(systemName: "sidebar.leading", title: String(localized: "Places"), id: "sidebar") { [weak self] in
            guard let self else { return }
            if isCollapsed { presentSidebar() }
            else if displayMode == .secondaryOnly { show(.primary) }
            else { hide(.primary) }
        }
    }

    private func makeNavigationBack() -> UIBarButtonItem {
        makeBarItem(systemName: "chevron.backward", title: String(localized: "Back"), id: "back") { [weak self] in
            self?.navigateBack()
        }
    }

    func configureSidebarButton(for controller: UIViewController, leadingItems: [UIBarButtonItem]? = nil) {
        guard controller === content.visibleTop, let navigation = controller.navigationController,
              let index = navigation.viewControllers.firstIndex(of: controller) else { return }
        prepareNavigationItems(for: controller, in: navigation, ancestors: Array(navigation.viewControllers.prefix(index)), leadingItems: leadingItems)
    }

    func prepareNavigationItems(
        for controller: UIViewController,
        in navigation: UINavigationController,
        ancestors: [UIViewController],
        leadingItems: [UIBarButtonItem]? = nil,
    ) {
        let item = controller.navigationItem
        let toggle = cachedItem(in: sidebarToggles, for: controller, make: makeSidebarToggle)
        let back = cachedItem(in: navigationBacks, for: controller, make: makeNavigationBack)
        let inSidebar = !isCollapsed && (announcedDisplayMode ?? displayMode) != .secondaryOnly
        toggle.image = UIImage(systemName: isCollapsed ? "bookmark" : "sidebar.leading")
        var buttons = (leadingItems ?? item.leftBarButtonItems ?? []).filter { $0 !== toggle && $0 !== back }
        if !controller.isEditing, !item.hidesBackButton {
            if !ancestors.isEmpty, buttons.isEmpty {
                back.menu = UIMenu(children: ancestors.reversed().map { destination in
                    UIAction(title: destination.navigationItem.title ?? destination.title ?? String(localized: "Back")) { [weak self, weak destination] _ in
                        guard let destination else { return }
                        self?.navigateBack(to: destination)
                    }
                })
                buttons.insert(back, at: 0)
            } else if ancestors.isEmpty, buttons.isEmpty,
                      let browser = controller as? FileBrowserViewController, hasParent(browser.directory)
            {
                back.menu = nil
                buttons.insert(back, at: 0)
            }
            navigation.interactivePopGestureRecognizer?.delegate = self
            if !inSidebar, controller is FileBrowserViewController { buttons.append(toggle) }
        }
        item.leftItemsSupplementBackButton = false
        let animated = animateToggleTransfer && !UIAccessibility.isReduceMotionEnabled
        if (item.leftBarButtonItems ?? []) != buttons {
            item.setLeftBarButtonItems(buttons.isEmpty ? nil : buttons, animated: animated)
        }
        sidebar.setColumnToggle(inSidebar ? columnToggle : nil, animated: animated)
    }

    private func hasParent(_ directory: String) -> Bool {
        guard directory != "/" else { return false }
        let local = FileSession.shared.local
        guard local.rootPath != "/" else { return true }
        return !local.rootAliases.contains(directory)
    }

    private func navigateBack(to requested: UIViewController? = nil) {
        guard let source = content.visibleTop, !source.isEditing, !source.navigationItem.hidesBackButton,
              let navigation = source.navigationController, navigation.transitionCoordinator == nil else { return }
        if navigation.viewControllers.count == 1 {
            guard requested == nil, let browser = source as? FileBrowserViewController, hasParent(browser.directory) else { return }
            let parent = FileBrowserViewController(directory: (browser.directory as NSString).deletingLastPathComponent)
            navigation.setViewControllers([parent, source], animated: false)
            navigation.popViewController(animated: true)
            return
        }
        let destination = requested ?? navigation.viewControllers[navigation.viewControllers.count - 2]
        let perform = { [weak self, weak source, weak navigation, weak destination] in
            guard let self, let source, let navigation, let destination,
                  content.visibleTop === source, navigation.topViewController === source,
                  navigation.viewControllers.contains(where: { $0 === destination }),
                  destination !== source else { return }
            navigation.popToViewController(destination, animated: true)
        }
        if let confirm = (source as? ViewerContainerViewController)?.confirmReplacement {
            confirm({}, perform)
        } else {
            perform()
        }
    }

    func open(_ path: String, select: String? = nil) {
        confirmLeavingContent { [weak self] in
            guard let self else { return }
            dismissSidebarSheet()
            content.showRoot(path, select: select)
            // Calling show(.secondary) while collapsed crashes on iOS 18.
            if !isCollapsed { show(.secondary) }
        }
    }

    func showDirectory(_ path: String, from screen: UIViewController) {
        if let navigation = screen.navigationController,
           let browser = navigation.viewControllers.last(where: { ($0 as? FileBrowserViewController)?.directory == path })
        {
            navigation.popToViewController(browser, animated: true)
            return
        }
        open(path)
    }

    func push(_ viewController: UIViewController, animated: Bool = true) {
        confirmLeavingContent(replacing: false) { [weak self] in
            self?.dismissSidebarSheet()
            self?.content.navigation?.pushViewController(viewController, animated: animated)
        }
    }

    func replace(_ viewController: UIViewController) {
        confirmLeavingContent { [weak self] in
            guard let self else { return }
            dismissSidebarSheet()
            if isCollapsed {
                var stack = content.navigation?.viewControllers ?? []
                if let top = stack.last, type(of: top) == type(of: viewController) { stack.removeLast() }
                stack.append(viewController)
                content.navigation?.setViewControllers(stack, animated: false)
            } else {
                content.navigation?.setViewControllers([viewController], animated: false)
                show(.secondary)
            }
        }
    }

    func openInNewTab(_ path: String) {
        content.captureCurrentTab()
        guard let tab = tabs.open(path) else { return openInCurrentTabAtCap(path) }
        guard !UIAccessibility.isReduceMotionEnabled, !content.isShowingOverview, view.window != nil else {
            content.showCurrentTab()
            return
        }
        content.showTabSwitcher(deferring: tab.id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.content.revealDeferredTab()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.content.showCurrentTab() }
        }
    }

    func openInNewTab(location: BackendLocation) {
        guard let screen = SidebarLocation.screen(for: location), !tabs.isFull else { return }
        content.captureCurrentTab()
        let directory = AppPreferences.shared.launchDirectory
        guard tabs.open(directory) != nil else { return }
        content.showCurrentTab(root: screen, beneath: isCollapsed ? FileBrowserViewController(directory: directory) : nil)
    }

    private func openInCurrentTabAtCap(_ path: String, select: String? = nil) {
        FeedbackAlert.show(
            String(localized: "Too Many Tabs"),
            message: String(localized: "This folder opened in the current tab. Close a tab to open a new one."),
        )
        confirmLeavingContent { [weak self] in
            guard let self else { return }
            if select == nil, let browser = content.navigation?.topViewController as? FileBrowserViewController {
                browser.open(directory: path)
            } else {
                content.showRoot(path, select: select)
            }
        }
    }

    func openFromLink(_ path: String, select: String? = nil) {
        content.captureCurrentTab()
        guard tabs.openFromLink(path, selection: select) else {
            openInCurrentTabAtCap(path, select: select)
            if !isCollapsed { show(.secondary) }
            return
        }
        content.showCurrentTab()
        if let select, let browser = content.navigation?.topViewController as? FileBrowserViewController,
           browser.directory == path
        {
            browser.reveal(select)
        }
        if !isCollapsed { show(.secondary) }
    }

    func presentTabSwitcher() { content.showTabSwitcher() }

    func selectTab(_ id: UUID) {
        content.captureCurrentTab()
        tabs.select(id)
        content.showCurrentTab()
    }

    func closeTab(_ id: UUID) { closeTabs([id][...]) }

    func closeAllTabs() {
        closeTabs(tabs.tabs.map(\.id)[...]) { [weak self] in
            guard let self else { return }
            tabs.closeAll()
            content.removeClosedTabs()
            content.showCurrentTab()
        }
    }

    private func closeTabs(_ ids: ArraySlice<UUID>, completion: (() -> Void)? = nil) {
        guard let id = ids.first else {
            if let completion { completion() } else { content.showTabSwitcher() }
            return
        }
        guard tabs.tabs.contains(where: { $0.id == id }) else { return closeTabs(ids.dropFirst(), completion: completion) }
        content.confirmClosingTab(id) { [weak self] in
            guard let self else { return }
            tabs.close(id)
            content.removeClosedTabs()
            closeTabs(ids.dropFirst(), completion: completion)
        }
    }

    private func confirmLeavingContent(replacing: Bool = true, _ leave: @escaping () -> Void) {
        content.showInstalledTab()
        if replacing, let nav = content.navigation as? TabNavigationController, nav.refusesRemoving(nav.viewControllers) { return }
        let navigation = content.navigation
        let source = navigation?.topViewController
        let viewer = navigation?.viewControllers.compactMap { $0 as? ViewerContainerViewController }.last
        let finish = { [weak self, weak navigation, weak source] in
            guard let self, content.navigation === navigation, navigation?.topViewController === source else { return }
            leave()
        }
        if let confirm = viewer?.confirmReplacement { confirm({}, finish) } else { leave() }
    }

    func rememberState() { content.captureCurrentTab() }

    func presentSidebar() {
        guard isCollapsed else { return show(.primary) }
        presentAsSheet(UINavigationController(rootViewController: SidebarViewController()))
    }

    private func dismissSidebarSheet() {
        let root = (presentedViewController as? UINavigationController)?.viewControllers.first
        if root is SidebarViewController || root is SettingsViewController { dismiss(animated: true) }
    }
}

extension RootSplitViewController: UISplitViewControllerDelegate {
    func splitViewController(_: UISplitViewController, willChangeTo displayMode: UISplitViewController.DisplayMode) {
        announcedDisplayMode = displayMode
        animateToggleTransfer = true
        content.refreshSidebarButton()
        animateToggleTransfer = false
    }

    func splitViewControllerDidCollapse(_: UISplitViewController) { syncContentColumn() }
    func splitViewControllerDidExpand(_: UISplitViewController) { syncContentColumn() }
}

extension RootSplitViewController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let top = content.visibleTop, let navigation = top.navigationController,
              gestureRecognizer === navigation.interactivePopGestureRecognizer,
              navigation.viewControllers.count > 1, navigation.transitionCoordinator == nil,
              (navigation as? TabNavigationController)?.isTransitionPending != true,
              !top.isEditing, !top.navigationItem.hidesBackButton, !top.isModalInPresentation else { return false }
        return true
    }
}
