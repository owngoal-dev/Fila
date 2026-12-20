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
        AppDelegate.handleAppWillEnterForeground()
    }

    func sceneDidBecomeActive(_: UIScene) {
        BackendComposition.host.drainSharedInbox()
        AppDelegate.syncAppForeground(true)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        FilaLog.info("scene backgrounded")
        shell?.rememberState()
        let hasForegroundScene = UIApplication.shared.connectedScenes.contains {
            $0 !== scene && ($0.activationState == .foregroundActive || $0.activationState == .foregroundInactive)
        }
        if !hasForegroundScene {
            AppDelegate.handleAppDidEnterBackground()
        }
    }

    private var shell: RootSplitViewController? { window?.rootViewController as? RootSplitViewController }
}
