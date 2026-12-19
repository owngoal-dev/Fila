import FilaLog
import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        FilaLog.info("scene connected: \(session.persistentIdentifier)")
        let window = UIWindow(windowScene: windowScene)
        let root = RootSplitViewController(sessionIdentifier: session.persistentIdentifier)
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        root.follow(connectionOptions.urlContexts)
    }

    func scene(_: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) { shell?.follow(contexts) }

    func sceneWillEnterForeground(_: UIScene) {
        BackendComposition.host.drainSharedInbox()
    }

    func sceneDidEnterBackground(_: UIScene) {
        FilaLog.info("scene backgrounded")
        shell?.rememberState()
    }

    private var shell: RootSplitViewController? { window?.rootViewController as? RootSplitViewController }
}
