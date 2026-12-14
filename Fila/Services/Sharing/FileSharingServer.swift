import FilaLog
import FilaProtocol
import FilaRemote
import Foundation
import UIKit

extension Notification.Name {
    static let filaRemoteServerChanged = Notification.Name("wiki.qaq.fila.remote")
}

@MainActor
final class FileSharingServer {
    static let shared = FileSharingServer()

    private(set) var status: WebDAVServer.Status = .stopped
    private(set) var log: [WebDAVServer.LogEntry] = []
    private(set) var startFailure: String?

    private let server = WebDAVServer(service: WebDAVFileService())
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var resolvingRoot = false
    private var startGeneration: UInt64 = 0

    var isRunning: Bool {
        if case .running = status { return true }
        return false
    }

    var isStarting: Bool { resolvingRoot || status == .starting }

    var addresses: [String] {
        guard case let .running(port) = status else { return [] }
        return RemoteAddress.localAddresses().map { "http://\($0):\(port)" }
    }

    private init() {
        server.onChange = { [weak self] in Task { @MainActor in self?.refresh() } }
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(applicationWillResign), name: UIApplication.willResignActiveNotification, object: nil)
        notifications.addObserver(self, selector: #selector(applicationDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    func start() {
        let preferences = AppPreferences.shared
        startFailure = nil
        resolvingRoot = true
        startGeneration &+= 1
        let generation = startGeneration
        refresh()
        Task {
            let service = WebDAVFileService()
            var root: FileDetails?
            if let resolved = await service.resolvedPath(of: preferences.serverRoot) {
                root = try? await service.details(of: resolved)
            }
            guard generation == startGeneration else { return }
            resolvingRoot = false
            guard let root, root.node.kind == .directory else {
                FilaLog.warning("sharing not started: \(preferences.serverRoot) is not a directory")
                startFailure = String(localized: "The shared folder is unavailable. Choose another folder and start sharing again.")
                refresh()
                return
            }
            start(root: root.path)
        }
    }

    private func start(root: String) {
        let preferences = AppPreferences.shared
        do {
            try server.start(.init(
                port: preferences.serverPort,
                username: preferences.serverUsername,
                password: preferences.serverPassword,
                root: root,
                advertisesBonjour: false,
                serviceName: UIDevice.current.name,
                webRoot: Bundle.main.url(forResource: "WebUI", withExtension: nil),
                typeIcon: { name, isDirectory in
                    await MainActor.run {
                        FilePresentation.image(kind: isDirectory ? .directory : .regular, name: name)?.pngData()
                    }
                },
            ))
        } catch {
            FilaLog.warning("sharing refused to start on port \(preferences.serverPort): \(error)")
            startFailure = String(localized: "Unable to start sharing. Check the port number and try again.")
        }
        refresh()
    }

    func stop() {
        startGeneration &+= 1
        resolvingRoot = false
        server.stop()
        endBackgroundTask()
        refresh()
    }

    func clearLog() { server.clearLog() }

    @objc private func applicationWillResign() {
        guard isRunning || isStarting else { return }
        guard AppPreferences.shared.keepsServerRunningInBackground else {
            stop()
            return
        }
        endBackgroundTask()
        background = UIApplication.shared.beginBackgroundTask(withName: "wiki.qaq.fila.webdav") { [weak self] in
            Task { @MainActor in self?.stop() }
        }
    }

    @objc private func applicationDidBecomeActive() { endBackgroundTask() }

    private func endBackgroundTask() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    private func refresh() {
        status = server.status
        log = server.log.reversed()
        NotificationCenter.default.post(name: .filaRemoteServerChanged, object: nil)
    }
}
