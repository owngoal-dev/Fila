#if canImport(UIKit)
    import UIKit

    @MainActor
    public protocol TabContentDecorationSource: AnyObject {
        func decorationCrumbs(for content: TabContentViewController) -> [PathBarView.Crumb]
        func tabContent(_ content: TabContentViewController, didSelectDecorationCrumb crumb: PathBarView.Crumb)
    }

    public final class DetailDecoration: TabContentDecorationSource {
        private weak var parent: TabContentViewController?
        private let own: PathBarView.Crumb
        private let parentCrumbs: [PathBarView.Crumb]

        public init(parent: TabContentViewController, title: String, target: String = "", icon: UIImage? = nil) {
            self.parent = parent
            own = PathBarView.Crumb(title: title, target: target, icon: icon)
            parentCrumbs = parent.crumbs
        }

        public func decorationCrumbs(for _: TabContentViewController) -> [PathBarView.Crumb] {
            (parent?.crumbs ?? parentCrumbs) + [own]
        }

        public func tabContent(_ content: TabContentViewController, didSelectDecorationCrumb crumb: PathBarView.Crumb) {
            guard let parent else { return }
            if crumb == parent.crumbs.last, let navigation = content.navigationController,
               navigation.viewControllers.contains(parent)
            {
                navigation.popToViewController(parent, animated: true)
            } else {
                parent.selectDecorationCrumb(crumb)
            }
        }
    }
#endif
