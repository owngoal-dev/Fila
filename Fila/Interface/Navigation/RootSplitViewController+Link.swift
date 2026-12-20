import FilaBackendKit
import FilaBackendUI
import FilaFileOps
import FilaLog
import FilaProtocol
import UIKit

private final class SecurityScopeHold {
    private let urls: [URL]

    init(_ urls: [URL]) {
        self.urls = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    deinit {
        urls.forEach { $0.stopAccessingSecurityScopedResource() }
    }
}

extension RootSplitViewController {
    func follow(_ contexts: Set<UIOpenURLContext>) {
        let files = contexts.map(\.url).filter(\.isFileURL)
        if !files.isEmpty { enqueueImportFiles(files) }
        for context in contexts where !context.url.isFileURL { follow(context.url) }
    }

    func follow(_ url: URL) {
        Task { @MainActor in
            guard let link = FilaLink(url) else {
                FilaLog.warning("link not recognised: \(url)")
                self.presentMessage(
                    String(localized: "Unsupported Link"),
                    message: String(localized: "Fila cannot open this link. Check the address and try again.")
                        + "\n\n" + String(url.absoluteString.prefix(200)),
                )
                return
            }
            FilaLog.info("following link \(url)")
            if link == .activate { return }
            await FileSession.shared.ready()
            self.follow(link)
        }
    }

    func follow(_ link: FilaLink) {
        switch link {
        case .activate: return
        case let .locate(path):
            let navigation = content.navigation
            locate(path) { folder, name in
                guard navigation == nil || self.content.navigation === navigation else { return }
                self.open(folder, select: name)
            }
        case let .directory(path): open(path)
        case let .newTab(path):
            locate(path) { folder, name in self.openFromLink(folder, select: name) }
        case let .reveal(path):
            open(parent(of: path), select: (path as NSString).lastPathComponent)
        case let .view(path):
            Task { await self.openFile(at: path, session: FileSession.shared) }
        case let .info(path): showProperties(of: path)
        case let .search(query, root): push(SearchViewController(root: root, query: query))
        case let .app(bundle, container): openApp(bundle: bundle, container: container)
        case .installedApps:
            guard let screen = SidebarLocation.screen(for: .root(of: .applications)) else {
                presentMessage(String(localized: "Applications Unavailable"), message: applicationsUnavailableMessage)
                return
            }
            push(screen)
        case .settings: presentSettings()
        }
    }

    private var applicationsUnavailableMessage: String {
        BackendComposition.registry.backend(.applications) == nil
            ? String(localized: "Applications are not included in this copy of Fila.")
            : String(localized: "Fila cannot see other apps on this device.")
    }

    private func locate(_ path: String, then show: @escaping @MainActor (_ folder: String, _ name: String?) -> Void) {
        Task {
            do {
                let details = try await FileSession.shared.perform(retryOnDisconnect: true) { try await $0.details(of: path) }
                guard self.viewIfLoaded?.window != nil else { return }
                if details.node.isNavigable { show(path, nil) }
                else { show(self.parent(of: path), (path as NSString).lastPathComponent) }
            } catch let failure as FilaFailure {
                TopPresenter.whenReady(from: self) { $0.report(failure) }
            } catch {}
        }
    }

    private func parent(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private func showProperties(of path: String) {
        Task {
            let session = FileSession.shared
            do {
                let details = try await session.perform(retryOnDisconnect: true) { try await $0.details(of: path) }
                TopPresenter.whenReady(from: self) {
                    $0.presentAsSheet(UINavigationController(
                        rootViewController: PropertiesViewController(details: details, link: session.link),
                    ))
                }
            } catch let failure as FilaFailure {
                TopPresenter.whenReady(from: self) { $0.report(failure) }
            } catch {}
        }
    }

    private func openApp(bundle: String, container: FilaLink.AppContainer) {
        Task {
            await FileSession.shared.ready()
            guard let applications = SystemCapabilities.applications, applications.isEnabled else {
                self.presentMessage(String(localized: "Applications Unavailable"), message: self.applicationsUnavailableMessage)
                return
            }
            guard let app = await applications.locate(bundleIdentifier: bundle) else {
                self.presentMessage(
                    String(localized: "App Not Found"),
                    message: String(localized: "“\(bundle)” is not installed on this device."),
                )
                return
            }
            switch container {
            case .bundle: self.open(app.bundlePath)
            case .data:
                guard let data = app.dataPath else {
                    self.presentMessage(
                        String(localized: "No App Data"),
                        message: String(localized: "Fila could not find App Data for \(app.name)."),
                    )
                    return
                }
                self.open(data)
            }
        }
    }

    // MARK: - File Import

    private func enqueueImportFiles(_ urls: [URL]) {
        let existing = Set(pendingFileImports.map { $0.standardizedFileURL.path })
        for url in urls where !existing.contains(url.standardizedFileURL.path) {
            pendingFileImports.append(url)
        }
        pendingFileImportTask?.cancel()
        pendingFileImportTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self, !Task.isCancelled else { return }
            let batch = pendingFileImports
            pendingFileImports.removeAll()
            pendingFileImportTask = nil
            guard !batch.isEmpty else { return }
            importFiles(batch)
        }
    }

    private func importFiles(_ urls: [URL]) {
        Task { @MainActor in
            let session = FileSession.shared
            await session.ready()
            if let first = urls.first, isInsideThisApp(first.path) {
                let parent = first.deletingLastPathComponent().path
                if session.local.servicePath(forAbsolute: parent) != nil {
                    self.open(parent, select: first.lastPathComponent)
                }
            }
            let names = urls.map(\.lastPathComponent)
            let paths = urls.map(\.path)
            let listed = ListFormatter.localizedString(byJoining: names.map { "“\($0)”" })
            let ours = paths.filter(isInsideThisApp)
            let externalURLs = urls.filter { !isInsideThisApp($0.path) }
            let theirs = externalURLs.map(\.path)
            let scopeHold = externalURLs.isEmpty ? nil : SecurityScopeHold(externalURLs)
            let picker = SaveDestinationViewController(
                directory: URL(fileURLWithPath: session.local.environment.inboxDirectory ?? session.local.rootPath, isDirectory: true),
                message: theirs.isEmpty
                    ? String(localized: "\(listed) will be moved into the folder you choose.")
                    : String(localized: "\(listed) will be copied into the folder you choose."),
                link: session.link,
            ) { destination in
                let home = destination.resolvingSymlinksInPath().path
                let incoming: ([String]) -> [String] = {
                    $0.filter { URL(fileURLWithPath: $0).deletingLastPathComponent().resolvingSymlinksInPath().path != home }
                }
                let toCopy = incoming(theirs), toMove = incoming(ours)
                if !toCopy.isEmpty {
                    session.operations.copy(toCopy, to: destination.path) { _ = scopeHold }
                }
                if !toMove.isEmpty { session.operations.move(toMove, to: destination.path) }
                self.open(destination.path, select: names.count == 1 ? names[0] : nil)
            }
            TopPresenter.whenReady(from: self) { $0.presentAsSheet(UINavigationController(rootViewController: picker)) }
        }
    }

    private func isInsideThisApp(_ path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return Self.handedRoots.contains { resolved.hasPrefix($0) }
    }

    private static let handedRoots: [String] = {
        var roots = [NSHomeDirectory()]
        if let group = SharedInbox.containerURL() {
            roots.append(group.path)
        }
        return roots.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path + "/" }
    }()
}
