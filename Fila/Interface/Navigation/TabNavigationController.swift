import FilaBackendUI
import FilaTerminal
import UIKit

final class TabNavigationController: UINavigationController {
    weak var owner: RootSplitViewController?
    var onToolbarVisibilityChanged: (() -> Void)?

    private lazy var bar = TabContentBar { [weak self] in self?.owner?.presentTabSwitcher() }
    private(set) var pendingPushes: [UIViewController] = []
    private var pendingTransition: (id: UUID, task: Task<Void, Never>)?
    private var transitionGeneration = 0

    var isTransitionPending: Bool { pendingTransition != nil }

    func prepareContent(_ controller: UIViewController) {
        guard let content = controller as? TabContentViewController else {
            assertionFailure("\(type(of: controller)) is in a tab but is not a TabContentViewController")
            return
        }
        if content.bar !== bar { content.bar = bar }
    }

    override func setToolbarHidden(_: Bool, animated: Bool) {
        super.setToolbarHidden(topViewController?.toolbarItems?.isEmpty != false, animated: animated)
        onToolbarVisibilityChanged?()
    }

    private func transition(
        to destination: UIViewController,
        animated: Bool,
        onto expectedTop: UIViewController?,
        perform: @escaping (_ animated: Bool) -> Void,
    ) {
        let content = destination as? PreparableContent
        let interactive = interactivePopGestureRecognizer.map { $0.state == .began || $0.state == .changed } ?? false
        let waits = animated && !interactive && content?.isPrepared == false
        guard waits || pendingTransition != nil else {
            if interactive, let content, !content.isPrepared {
                Task { await content.prepare(within: FilaUI.preparationBudget) }
            }
            pendingPushes.removeAll { $0 === destination }
            perform(animated)
            return
        }
        let previous = pendingTransition?.task
        let generation = transitionGeneration
        let id = UUID()
        let task = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, self?.transitionGeneration == generation else { return }
            if waits, let content { await content.prepare(within: FilaUI.preparationBudget) }
            guard let self, generation == transitionGeneration else { return }
            pendingPushes.removeAll { $0 === destination }
            if pendingTransition?.id == id { pendingTransition = nil }
            guard topViewController === expectedTop else { return }
            perform(animated && viewIfLoaded?.window != nil)
        }
        pendingTransition = (id, task)
    }

    private func dropPendingTransitions() {
        pendingPushes.removeAll()
        transitionGeneration += 1
        pendingTransition?.task.cancel()
        pendingTransition = nil
    }

    private func prepareBeneathTop() {
        let prepare = { [weak self] in
            guard let self, viewControllers.count > 1,
                  let content = viewControllers[viewControllers.count - 2] as? PreparableContent,
                  !content.isPrepared else { return }
            Task { await content.prepare(within: FilaUI.preparationBudget) }
        }
        if let coordinator = transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { if !$0.isCancelled { prepare() } }
        } else {
            prepare()
        }
    }

    override func pushViewController(_ viewController: UIViewController, animated: Bool) {
        owner?.prepareNavigationItems(for: viewController, in: self, ancestors: viewControllers + pendingPushes)
        prepareContent(viewController)
        let expectedTop = pendingPushes.last ?? topViewController
        pendingPushes.append(viewController)
        transition(to: viewController, animated: animated, onto: expectedTop) { [weak self] animated in
            self?.pushNow(viewController, animated: animated)
        }
    }

    private func pushNow(_ viewController: UIViewController, animated: Bool) {
        super.pushViewController(viewController, animated: animated)
        prepareBeneathTop()
    }

    override func setViewControllers(_ viewControllers: [UIViewController], animated: Bool) {
        let outgoing = self.viewControllers.filter { current in !viewControllers.contains { $0 === current } }
        guard !refusesRemoving(outgoing) else { return }
        dropPendingTransitions()
        for (index, controller) in viewControllers.enumerated() {
            owner?.prepareNavigationItems(for: controller, in: self, ancestors: Array(viewControllers.prefix(index)))
            prepareContent(controller)
        }
        super.setViewControllers(viewControllers, animated: animated)
    }

    override func popViewController(animated: Bool) -> UIViewController? {
        guard viewControllers.count > 1, let destination = viewControllers.dropLast().last else { return nil }
        return popNow(to: destination, animated: animated)?.last
    }

    override func popToViewController(_ viewController: UIViewController, animated: Bool) -> [UIViewController]? {
        popNow(to: viewController, animated: animated)
    }

    override func popToRootViewController(animated: Bool) -> [UIViewController]? {
        viewControllers.first.flatMap { popNow(to: $0, animated: animated) }
    }

    private func popNow(to destination: UIViewController, animated: Bool) -> [UIViewController]? {
        guard let index = viewControllers.firstIndex(of: destination), index < viewControllers.count - 1 else { return nil }
        let popped = Array(viewControllers[(index + 1)...])
        guard !refusesRemoving(popped) else { return nil }
        dropPendingTransitions()
        owner?.prepareNavigationItems(for: destination, in: self, ancestors: Array(viewControllers.prefix(index)))
        transition(to: destination, animated: animated, onto: topViewController) { [weak self] animated in
            guard let self, viewControllers.contains(where: { $0 === destination }) else { return }
            _ = superPopToViewController(destination, animated: animated)
            prepareBeneathTop()
        }
        return popped
    }

    private func superPopToViewController(_ destination: UIViewController, animated: Bool) -> [UIViewController]? {
        super.popToViewController(destination, animated: animated)
    }

    /// Refuses removing an active package-install terminal so its pty/dpkg session is not hung up.
    func refusesRemoving(_ outgoing: [UIViewController]) -> Bool {
        guard outgoing.contains(where: { ($0 as? TerminalViewController)?.refusesLeaving == true }) else { return false }
        FeedbackAlert.show(
            String(localized: "Installation in Progress"),
            message: String(localized: "Wait for the current installation to finish, then try again."),
        )
        return true
    }
}
