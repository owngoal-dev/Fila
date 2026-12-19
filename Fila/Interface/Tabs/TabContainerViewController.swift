import FilaBackendUI
import FilaLog
import SnapKit
import Then
import UIKit

final class TabContainerViewController: UIViewController {
    private struct Content {
        let navigation: UINavigationController
        var preview: UIImage?
    }

    private enum Appearance { case hidden, appearing, visible, disappearing }

    weak var owner: RootSplitViewController?
    let store: BrowserTabStore

    private var tabs: [UUID: Content] = [:]
    private(set) var installedTabID: UUID?
    private var displayed: UIViewController?
    private var appearance: Appearance = .hidden
    private var transition: UIViewPropertyAnimator?
    private var settled = false
    private var connectionTask: Task<Void, Never>?
    private var jumpGeneration = 0
    private lazy var tasksPanel = TasksPanelView().then {
        $0.onTap = { TransfersViewController.presentAsSheet() }
        $0.onVisibilityChange = { [weak self] _ in self?.updateTasksPanelLayout() }
    }
    private var tasksPanelBottomConstraint: Constraint?

    init(store: BrowserTabStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    deinit { connectionTask?.cancel() }

    var navigation: UINavigationController? { installedTabID.flatMap { tabs[$0]?.navigation } }
    var visibleTop: UIViewController? { (displayed as? UINavigationController)?.topViewController }
    var isShowingOverview: Bool { overview(in: displayed) != nil }

    func showInstalledTab() {
        guard let id = installedTabID, tabs[id] != nil, store.tabs.contains(where: { $0.id == id }) else {
            showCurrentTab()
            return
        }
        showTab(id) { preconditionFailure("the installed tab has a navigation") }
    }

    func refreshSidebarButton() {
        if let top = visibleTop { owner?.configureSidebarButton(for: top) }
    }

    func move(to host: UIViewController) {
        guard parent !== host else { return }
        finishTransition()
        if parent != nil {
            willMove(toParent: nil)
            view.removeFromSuperview()
            removeFromParent()
        }
        host.addChild(self)
        host.view.addSubview(view)
        view.snp.makeConstraints { $0.edges.equalToSuperview() }
        didMove(toParent: host)
    }

    override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }

    override func viewDidLoad() {
        super.viewDidLoad()
        if #available(iOS 17.0, *) { view.keyboardLayoutGuide.usesBottomSafeArea = false }
        view.addSubview(tasksPanel)
        tasksPanel.snp.makeConstraints {
            $0.centerX.equalTo(view.safeAreaLayoutGuide)
            $0.leading.greaterThanOrEqualTo(view.safeAreaLayoutGuide).inset(16)
            $0.trailing.lessThanOrEqualTo(view.safeAreaLayoutGuide).inset(16)
            $0.width.lessThanOrEqualTo(420)
            $0.width.equalTo(420).priority(.high)
            tasksPanelBottomConstraint = $0.bottom.equalTo(view.snp.bottom).offset(-12).priority(.high).constraint
            $0.bottom.lessThanOrEqualTo(view.keyboardLayoutGuide.snp.top).offset(-10)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateTasksPanelLayout()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateTasksPanelLayout()
    }

    private func updateTasksPanelLayout() {
        tasksPanel.setSuppressed(isShowingOverview)
        guard let bottomConstraint = tasksPanelBottomConstraint else { return }
        let bottomOffset: CGFloat
        if let nav = displayed as? UINavigationController, !nav.isToolbarHidden {
            var clearance = view.safeAreaInsets.bottom + 64
            if nav.toolbar.window != nil, nav.toolbar.bounds.height > 0 {
                let toolbarFrame = nav.toolbar.convert(nav.toolbar.bounds, to: view)
                clearance = max(clearance, view.bounds.maxY - toolbarFrame.minY)
            }
            if let topInsets = nav.topViewController?.viewIfLoaded?.safeAreaInsets.bottom {
                clearance = max(clearance, topInsets)
            }
            bottomOffset = -(clearance + 10)
        } else {
            bottomOffset = -(view.safeAreaInsets.bottom + 12)
        }
        bottomConstraint.update(offset: bottomOffset)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        appearance = .appearing
        displayed?.beginAppearanceTransition(true, animated: animated)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if appearance == .appearing { displayed?.endAppearanceTransition() }
        appearance = .visible
        refreshSidebarButton()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        appearance = .disappearing
        displayed?.beginAppearanceTransition(false, animated: animated)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if appearance == .disappearing { displayed?.endAppearanceTransition() }
        appearance = .hidden
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        finishTransition()
    }

    func showCurrentTab() {
        guard FileSession.shared.hello != nil else {
            if connectionTask == nil {
                showConnecting()
                connectionTask = Task { [weak self] in
                    await FileSession.shared.ready()
                    guard !Task.isCancelled, let self else { return }
                    connectionTask = nil
                    showCurrentTab()
                }
            }
            return
        }
        let tab = store.current
        showTab(tab.id) { makeNavigation(Self.browsers(for: tab)) }
        removeClosedTabs()
    }

    func showCurrentTab(root: UIViewController, beneath: UIViewController? = nil) {
        showTab(store.currentID) { makeNavigation(beneath.map { [$0, root] } ?? [root]) }
        removeClosedTabs()
    }

    private func makeNavigation(_ stack: [UIViewController]) -> TabNavigationController {
        let navigation = TabNavigationController()
        navigation.owner = owner
        navigation.onToolbarVisibilityChanged = { [weak self] in self?.updateTasksPanelLayout() }
        navigation.setViewControllers(stack, animated: false)
        return navigation
    }

    func removeClosedTabs() {
        let remaining = Set(store.tabs.map(\.id))
        for id in tabs.keys where !remaining.contains(id) {
            guard let closed = tabs.removeValue(forKey: id)?.navigation else { continue }
            closed.willMove(toParent: nil)
            closed.viewIfLoaded?.removeFromSuperview()
            closed.removeFromParent()
            if installedTabID == id { installedTabID = nil }
            if displayed === closed { displayed = nil }
        }
    }

    func confirmClosingTab(_ id: UUID, confirmed: @escaping () -> Void) {
        guard let navigation = tabs[id]?.navigation,
              let viewer = navigation.viewControllers.compactMap({ $0 as? ViewerContainerViewController }).last,
              let confirm = viewer.confirmReplacement else { return confirmed() }
        let source = navigation.topViewController
        confirm({ [weak self] in self?.shell?.selectTab(id) }, { [weak self, weak navigation, weak source] in
            guard let self, let navigation, let source,
                  tabs[id]?.navigation === navigation, navigation.topViewController === source else { return }
            showTabSwitcher()
            confirmed()
        })
    }

    private func showConnecting() {
        let waiting = UIViewController()
        waiting.view.backgroundColor = .systemBackground
        let label = UILabel().then {
            $0.text = String(localized: "Connecting…")
            $0.font = .preferredFont(forTextStyle: .body)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
        }
        waiting.view.addSubview(label)
        label.snp.makeConstraints { $0.center.equalTo(waiting.view.safeAreaLayoutGuide) }
        display(UINavigationController(rootViewController: waiting))
    }

    private static func browsers(for tab: BrowserTab) -> [UIViewController] {
        tab.stack.enumerated().map { index, path in
            let browser = FileBrowserViewController(
                directory: path,
                select: index == tab.stack.count - 1 ? tab.selection : nil,
            )
            browser.restoredScrollOffset = tab.offsets[path]
            return browser
        }
    }

    private func showTab(_ id: UUID, makeNavigation: () -> UINavigationController) {
        if installedTabID != id { capturePreview() }
        if tabs[id] == nil {
            let navigation = makeNavigation()
            navigation.delegate = self
            tabs[id] = Content(navigation: navigation)
        }
        installedTabID = id
        if let navigation { display(navigation) }
    }

    func showRoot(_ path: String, select: String?) {
        if let id = installedTabID, let navigation, store.tabs.contains(where: { $0.id == id }) {
            store.select(id)
            jumpGeneration += 1
            let generation = jumpGeneration
            var tab = BrowserTab(path: path)
            tab.selection = select
            let browsers = Self.browsers(for: tab)
            let install = { [weak self, weak navigation] in
                guard let self, let navigation else { return }
                store.record(id, stack: [path], offsets: [:], selection: select)
                tabs[id]?.preview = nil
                navigation.setViewControllers(browsers, animated: false)
            }
            if let rootController = browsers.last, let root = rootController as? PreparableContent {
                (navigation as? TabNavigationController)?.prepareContent(rootController)
                Task { [weak self] in
                    await root.prepare(within: FilaUI.preparationBudget)
                    guard let self, generation == jumpGeneration, installedTabID == id else {
                        FilaLog.verbose("jump to \(path) overtaken")
                        return
                    }
                    install()
                }
            } else {
                install()
            }
        } else {
            store.record(store.currentID, stack: [path], offsets: [:], selection: select)
        }
        showCurrentTab()
    }

    func captureCurrentTab() {
        guard let id = installedTabID, let navigation else { return }
        let browsers = navigation.viewControllers.compactMap { $0 as? FileBrowserViewController }
        guard !browsers.isEmpty else { return }
        let offsets = Dictionary(browsers.map { ($0.directory, $0.scrollOffset) }, uniquingKeysWith: { _, latest in latest })
        let top = browsers.last
        let selection = (top?.isViewLoaded ?? false) ? top?.selectedPaths().first : nil
        store.record(
            id,
            stack: browsers.map(\.directory),
            offsets: offsets,
            selection: selection.map { URL(fileURLWithPath: $0).lastPathComponent },
        )
    }

    func showTabSwitcher(deferring: UUID? = nil) {
        guard !isShowingOverview else { return }
        captureCurrentTab()
        capturePreview()
        display(UINavigationController(rootViewController: TabSwitcherViewController(content: self, deferring: deferring)))
    }

    func revealDeferredTab() { overview(in: displayed)?.revealDeferred() }

    func preview(for tab: BrowserTab) -> (title: String, image: UIImage?) {
        let content = tabs[tab.id]
        let top = content?.navigation.topViewController
        return (top?.navigationItem.title ?? top?.title ?? tab.title, content?.preview)
    }

    private func capturePreview() {
        guard transition == nil, let id = installedTabID, let navigation, displayed === navigation,
              let surface = navigation.topViewController?.viewIfLoaded, surface.window != nil else { return }
        let full = surface.bounds.inset(by: surface.safeAreaInsets)
        guard full.width > 0, full.height > 0 else { return }
        let bounds = TabSwitcherViewController.thumbnailRegion(in: full, direction: surface.effectiveUserInterfaceLayoutDirection)
        let scale = min(1, TabSwitcherViewController.thumbnailRenderWidth / bounds.width)
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(surface.traitCollection.displayScale, 2)
        format.opaque = true
        let target = surface.bounds.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            .applying(CGAffineTransform(scaleX: scale, y: scale))
        var drewContent = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.systemBackground.resolvedColor(with: surface.traitCollection).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            // Fallback to synchronous render if render server refuses on-screen frame (iOS 16 #31).
            drewContent = surface.drawHierarchy(in: target, afterScreenUpdates: false)
            if !drewContent {
                drewContent = surface.drawHierarchy(in: target, afterScreenUpdates: true)
                FilaLog.info("tab preview: on-screen frame refused, forced render \(drewContent ? "drawn" : "refused")")
            }
        }
        if drewContent { tabs[id]?.preview = image }
    }

    private func display(_ next: UIViewController) {
        guard displayed !== next else { return }
        loadViewIfNeeded()
        finishTransition()
        let previous = displayed
        previous?.viewIfLoaded?.endEditing(true)
        let animate = prepareTransition(from: previous, to: next)
        let added = next.parent == nil
        if added { addChild(next) }
        let appearing = appearance == .appearing
        let visible = appearing || appearance == .visible
        if appearing || appearance == .disappearing {
            previous?.endAppearanceTransition()
            if appearance == .disappearing { appearance = .hidden }
        }
        if visible {
            previous?.beginAppearanceTransition(false, animated: false)
            next.beginAppearanceTransition(true, animated: false)
        }
        previous?.viewIfLoaded?.removeFromSuperview()
        view.insertSubview(next.view, belowSubview: tasksPanel)
        next.view.snp.makeConstraints { $0.edges.equalToSuperview() }
        displayed = next
        updateTasksPanelLayout()
        refreshSidebarButton()
        if added { next.didMove(toParent: self) }
        if visible {
            previous?.endAppearanceTransition()
            if !appearing { next.endAppearanceTransition() }
        }
        if let previous, !tabs.values.contains(where: { $0.navigation === previous }) {
            previous.willMove(toParent: nil)
            previous.removeFromParent()
        }
        settled = false
        DispatchQueue.main.async { [weak self] in self?.settled = true }
        animate?()
    }

    // MARK: - Overview transition

    private func overview(in controller: UIViewController?) -> TabSwitcherViewController? {
        (controller as? UINavigationController)?.viewControllers.first as? TabSwitcherViewController
    }

    private func prepareTransition(from previous: UIViewController?, to next: UIViewController) -> (() -> Void)? {
        let opening = overview(in: next), closing = overview(in: previous)
        guard (opening == nil) != (closing == nil), settled, appearance == .visible,
              let id = installedTabID, let outgoing = previous?.viewIfLoaded, outgoing.window != nil,
              let snapshot = outgoing.snapshotView(afterScreenUpdates: false) else { return nil }
        if UIAccessibility.isReduceMotionEnabled { return { self.crossfade(snapshot) } }
        if let closing {
            guard let card = closing.cardFrame(for: id, in: view, scrollingIntoView: false) else {
                return { self.crossfade(snapshot) }
            }
            return { [self] in
                view.layoutIfNeeded()
                snapshot.frame = view.bounds
                view.insertSubview(snapshot, belowSubview: next.view)
                zoom(page: next.view, content: contentRect(of: next), backdrop: snapshot, card: card, expanding: true)
            }
        }
        let content = contentRect(of: previous)
        return { [self] in
            view.layoutIfNeeded()
            guard let card = opening?.cardFrame(for: id, in: view, scrollingIntoView: true) else { return crossfade(snapshot) }
            snapshot.frame = view.bounds
            view.addSubview(snapshot)
            zoom(page: snapshot, content: content, backdrop: next.view, card: card, expanding: false)
        }
    }

    private func contentRect(of controller: UIViewController?) -> CGRect {
        guard let page = (controller as? UINavigationController)?.topViewController?.viewIfLoaded else { return view.bounds }
        let full = page.convert(page.bounds.inset(by: page.safeAreaInsets), to: view)
        return TabSwitcherViewController.thumbnailRegion(in: full, direction: page.effectiveUserInterfaceLayoutDirection)
    }

    private func zoom(page: UIView, content: CGRect, backdrop: UIView, card: CGRect, expanding: Bool) {
        let bounds = view.bounds
        let scale = card.width / content.width
        let shrunk = CGAffineTransform(
            translationX: card.minX - (bounds.midX + (content.minX - bounds.midX) * scale),
            y: card.minY - (bounds.midY + (content.minY - bounds.midY) * scale),
        ).scaledBy(x: scale, y: scale)
        let cardMask = CGRect(x: content.minX, y: content.minY, width: content.width, height: card.height / scale)
        let radius = TabSwitcherViewController.cardCornerRadius / scale
        let mask = UIView(frame: expanding ? cardMask : bounds)
        mask.backgroundColor = .black
        mask.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        mask.layer.cornerRadius = expanding ? radius : 0
        page.mask = mask
        page.transform = expanding ? shrunk : .identity
        page.alpha = expanding ? 0 : 1
        backdrop.alpha = expanding ? 1 : 0
        backdrop.transform = .identity
        let animator = UIViewPropertyAnimator(duration: 0.4, dampingRatio: 0.85) {
            mask.frame = expanding ? bounds : cardMask
            mask.layer.cornerRadius = expanding ? 0 : radius
            page.transform = expanding ? .identity : shrunk
            backdrop.alpha = expanding ? 0 : 1
            backdrop.transform = expanding ? CGAffineTransform(scaleX: 1.06, y: 1.06) : .identity
        }
        if expanding {
            UIView.animate(withDuration: 0.12) { page.alpha = 1 }
        } else {
            animator.addAnimations({ page.alpha = 0 }, delayFactor: 0.7)
        }
        animator.addCompletion { _ in
            page.mask = nil
            page.transform = .identity
            page.alpha = 1
            backdrop.alpha = 1
            backdrop.transform = .identity
        }
        start(animator, removing: expanding ? backdrop : page)
    }

    private func crossfade(_ snapshot: UIView) {
        snapshot.frame = view.bounds
        view.addSubview(snapshot)
        start(UIViewPropertyAnimator(duration: 0.25, curve: .easeInOut) { snapshot.alpha = 0 }, removing: snapshot)
    }

    private func start(_ animator: UIViewPropertyAnimator, removing overlay: UIView) {
        view.isUserInteractionEnabled = false
        animator.addCompletion { [weak self] _ in
            overlay.removeFromSuperview()
            self?.transition = nil
            self?.view.isUserInteractionEnabled = true
        }
        transition = animator
        animator.startAnimation()
    }

    private func finishTransition() {
        guard let transition, transition.state == .active else { return }
        transition.stopAnimation(false)
        transition.finishAnimation(at: .end)
    }
}

extension TabContainerViewController: UINavigationControllerDelegate {
    func navigationController(_ navigation: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        owner?.configureSidebarButton(for: viewController)
        navigation.setNavigationBarHidden(false, animated: animated)
        navigation.setToolbarHidden(viewController.toolbarItems?.isEmpty != false, animated: animated)
        updateTasksPanelLayout()
    }

    func navigationController(_ navigation: UINavigationController, didShow viewController: UIViewController, animated _: Bool) {
        guard navigation === self.navigation else { return }
        owner?.configureSidebarButton(for: viewController)
        captureCurrentTab()
        updateTasksPanelLayout()
    }
}
