import FilaBackendUI
import UIKit

final class LocalPathDecoration: TabContentDecorationSource {
    private let path: String
    private let isDirectory: Bool
    private let icon: UIImage?
    private let screen: PathBarView.Crumb?

    init(path: String, icon: UIImage?, screen: PathBarView.Crumb? = nil) {
        self.path = path
        isDirectory = false
        self.icon = icon
        self.screen = screen
    }

    init(directory: String, screen: PathBarView.Crumb) {
        path = directory
        isDirectory = true
        icon = nil
        self.screen = screen
    }

    func decorationCrumbs(for _: TabContentViewController) -> [PathBarView.Crumb] {
        let item = isDirectory ? PathBarView.localCrumbs(for: path) : PathBarView.localCrumbs(forFile: path, icon: icon)
        return item + (screen.map { [$0] } ?? [])
    }

    func tabContent(_ content: TabContentViewController, didSelectDecorationCrumb crumb: PathBarView.Crumb) {
        let target = !isDirectory && crumb.target == path ? (path as NSString).deletingLastPathComponent : crumb.target
        content.shell?.showDirectory(target, from: content)
    }
}
