import AlertController
import FilaBackendKit
import FilaBackendUI
import FilaLog
import FilaTerminal
import UIKit

final class AppDelegate: UIResponder, UIApplicationDelegate {
    @MainActor private static var backgroundStateTask: UIBackgroundTaskIdentifier = .invalid
    @MainActor private static var foregroundSyncTask: Task<Void, Never>?

    func application(_: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        do { try TerminalTemporaryFiles.cleanup() }
        catch { FilaLog.error("Terminal configuration cleanup failed: \(error)") }
        BrowserTabStore.launchedAt = Date()
        DeviceIcons.prewarm()
        Self.watchExecutable { [weak self] in self?.offerRelaunch() }
        AlertControllerConfiguration.accentColor = UIColor(named: "AccentColor") ?? .systemBlue
        AlertControllerConfiguration.alertImage = UIImage(named: "AppIconMark")
        BackendScreens.shell = AppBackendShell()
        TaskNotifications.shared.configure()
        let info = Bundle.main.infoDictionary
        FilaLog.info(
            "Fila \(info?["CFBundleShortVersionString"] as? String ?? "?")"
                + " (\(info?["CFBundleVersion"] as? String ?? "?"))"
                + " on \(ProcessInfo.processInfo.operatingSystemVersionString)",
        )
        Task {
            do { try await FileSession.shared.prepareTemporaryFiles() }
            catch { FilaLog.error("Temporary workspace preparation failed: \(error)") }
        }
        return true
    }

    func application(
        _: UIApplication,
        configurationForConnecting session: UISceneSession,
        options _: UIScene.ConnectionOptions,
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    func application(_: UIApplication, didDiscardSceneSessions sessions: Set<UISceneSession>) {
        FilaLog.info("\(sessions.count) scene session(s) discarded")
        BrowserTabStore.forget(sessions.map(\.persistentIdentifier))
    }

    func applicationDidReceiveMemoryWarning(_: UIApplication) { FilaLog.warning("memory warning") }

    func applicationDidEnterBackground(_: UIApplication) {
        Self.handleAppDidEnterBackground()
    }

    func applicationWillEnterForeground(_: UIApplication) {
        Self.handleAppWillEnterForeground()
    }

    @MainActor
    static func handleAppWillEnterForeground() {
        endBackgroundStateTask()
        BackendComposition.host.drainSharedInbox()
        BackendComposition.fileBackends.forEach { $0.setObservationPaused(false) }
        FileSession.shared.operations.reconcileDaemonJobs(failMissingPersistent: true)
        syncAppForeground(true)
    }

    @MainActor
    static func handleAppDidEnterBackground() {
        BackendComposition.fileBackends.forEach { $0.setObservationPaused(true) }
        endBackgroundStateTask()
        backgroundStateTask = UIApplication.shared.beginBackgroundTask(withName: "wiki.qaq.fila.background-state") {
            Task { @MainActor in endBackgroundStateTask() }
        }
        syncAppForeground(false) { endBackgroundStateTask() }
    }

    @MainActor
    static func syncAppForeground(_ foreground: Bool, onComplete: (@MainActor () -> Void)? = nil) {
        let previous = foregroundSyncTask
        foregroundSyncTask = Task { @MainActor in
            await previous?.value
            try? await FileSession.shared.link.setAppForeground(foreground)
            onComplete?()
        }
    }

    @MainActor
    private static func endBackgroundStateTask() {
        guard backgroundStateTask != .invalid else { return }
        let task = backgroundStateTask
        backgroundStateTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    func applicationWillTerminate(_: UIApplication) {
        FilaLog.info("terminating")
        do { try TerminalTemporaryFiles.cleanup() }
        catch { FilaLog.error("Terminal configuration cleanup failed: \(error)") }
        FileSession.shared.cleanupTemporaryFiles()
        FileSession.shared.link.invalidate()
    }

    private func offerRelaunch() {
        FilaLog.info("executable replaced by an update")
        TopPresenter.whenReady { top in
            let alert = AlertViewController(
                title: String.LocalizationValue("Fila Was Updated"),
                message: String.LocalizationValue("This is still the old version. Quit Fila and open it again to use the new one."),
            ) { context in
                context.addAction(title: String.LocalizationValue("Later")) { context.dispose() }
                context.addAction(title: String.LocalizationValue("Quit Fila"), attribute: .accent) {
                    context.dispose { Self.quietExit { self.applicationWillTerminate(.shared) } }
                }
            }
            top.present(alert, animated: true)
        }
    }

    /// Detects dpkg replacing the running binary via kqueue link-count drop to zero.
    private static func watchExecutable(_ replaced: @escaping () -> Void) {
        guard let path = Bundle.main.executablePath else { return }
        let descriptor = open(path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.delete, .link], queue: .main)
        let check = {
            guard !source.isCancelled else { return }
            var status = stat()
            guard fstat(descriptor, &status) == 0, status.st_nlink == 0 else { return }
            source.cancel()
            replaced()
        }
        source.setEventHandler(handler: check)
        source.setRegistrationHandler(handler: check)
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    @MainActor
    private static func quietExit(cleanup: @escaping @MainActor () -> Void) {
        let application = UIApplication.shared
        let task = application.beginBackgroundTask()
        // UIApplication responds to `suspend`; NSXPCConnection borrows the selector name.
        application.perform(#selector(NSXPCConnection.suspend))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            cleanup()
            application.endBackgroundTask(task)
            exit(EXIT_SUCCESS)
        }
    }
}
