import FilaProtocol
import Then
import UIKit

extension UIBarButtonItem {
    static func icon(
        systemName: String,
        title: String? = nil,
        label: String? = nil,
        style: UIBarButtonItem.Style = .plain,
        menu: UIMenu? = nil,
        action: (() -> Void)? = nil,
    ) -> UIBarButtonItem {
        let item = UIBarButtonItem(
            image: UIImage(systemName: systemName),
            primaryAction: action.map { handler in UIAction { _ in handler() } },
            menu: menu,
        )
        if style != .plain { item.style = style }
        if let title { item.title = title }
        if let accessibility = label ?? title { item.accessibilityLabel = accessibility }
        return item
    }
}

extension UIViewController {
    var shell: RootSplitViewController? {
        view.window?.rootViewController as? RootSplitViewController
    }

    func anchor(_ controller: UIViewController, to view: UIView) {
        controller.popoverPresentationController?.do {
            $0.sourceView = view
            $0.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
        }
    }

    func openFile(at path: String, session: FileSession, gallery: ImageGallery? = nil) async {
        do {
            let details = try await session.perform(retryOnDisconnect: true) { try await $0.details(of: path) }
            if details.node.isNavigable { session.noteVisit(directory: path) }
            await openFile(details, session: session, gallery: gallery)
        } catch let failure as FilaFailure {
            TopPresenter.whenReady(from: self) { $0.report(failure) }
        } catch {}
    }

    func openFile(_ details: FileDetails, session: FileSession, gallery: ImageGallery? = nil) async {
        let shell = shell
        let navigation = navigationController ?? shell?.content.navigation
        let source = navigation?.topViewController
        let viewer = await ViewerRegistry.makeViewer(for: details, link: session.link, gallery: gallery)
            ?? PropertiesViewController(details: details, link: session.link)
        guard !Task.isCancelled, let navigation, navigation.topViewController === source else { return }
        if navigationController != nil {
            guard navigation.viewIfLoaded?.window != nil else { return }
            navigation.pushViewController(viewer, animated: true)
        } else {
            guard let shell, shell.content.navigation === navigation else { return }
            shell.push(viewer)
        }
    }
}
