import AlertController
import FilaBackendKit
import FilaProtocol
import FilaTerminal
import UIKit

extension FileActions {
    private static var appInstallInFlight = false

    func installAction(_ path: String, node: FileNode, confirm: @escaping (@escaping () -> Void) -> Void) -> UIAction? {
        guard node.kind == .regular else { return nil }
        let name = (path as NSString).lastPathComponent
        let install: () -> Void
        switch (path as NSString).pathExtension.lowercased() {
        case "deb":
            guard SystemCapabilities.runsPrograms else { return nil }
            install = { [self] in promptInstallPackage(path) }
        case "tipa":
            guard let backend = session.hello?.backend, backend != .local(reach: .container) else { return nil }
            install = { [self] in
                confirmDestruction(
                    title: String(localized: "Open in TrollStore?"),
                    message: String(localized: "Choose TrollStore to install “\(name)” without the system installer."),
                    confirm: String(localized: "Open"),
                ) { self.share([path]) }
            }
        case "ipa":
            guard let backend = session.hello?.backend, backend != .local(reach: .container),
                  let applications = SystemCapabilities.applications else { return nil }
            install = { [self] in promptInstallApp(path, applications: applications) }
        default: return nil
        }
        return UIAction(title: String(localized: "Install…"), image: UIImage(systemName: "arrow.down.app")) { _ in
            confirm(install)
        }
    }

    private func promptInstallPackage(_ path: String) {
        let name = (path as NSString).lastPathComponent
        Task {
            let staged: URL
            do { staged = try await session.stage(path) } catch { report(error); return }
            let cleanup: @MainActor @Sendable () -> Void = { [self] in
                do { try FileManager.default.removeItem(at: staged.deletingLastPathComponent()) } catch { report(error) }
            }
            do {
                let manifest = try await DebianPackage.manifest(ofDebAt: staged.path, session: session)
                // Self-upgrade restarts `filad`, hanging up the terminal running dpkg.
                guard manifest.package != Bundle.main.bundleIdentifier else {
                    throw ViewerFailure.unsupportedContent(String(localized: "“\(name)” is Fila itself and cannot be installed from here. Install it with your package manager."))
                }
                guard let presenter = activePresenter else { cleanup(); return }
                let alert = AlertViewController(
                    title: String.LocalizationValue("Install Package?"),
                    message: String.LocalizationValue("Installs “\(name)” as root with dpkg. A faulty package can damage the system environment or leave the device unable to start. This cannot be undone."),
                ) { context in
                    context.addAction(title: String.LocalizationValue("Cancel")) { context.dispose { cleanup() } }
                    context.addAction(title: String.LocalizationValue("Install"), attribute: .accent) {
                        context.dispose {
                            if !self.openTerminal(.installPackage(path: staged.path), user: .root, onProcessExit: cleanup) {
                                cleanup()
                            }
                        }
                    }
                }
                presenter.present(alert, animated: true)
            } catch { cleanup(); report(error) }
        }
    }

    private func promptInstallApp(_ path: String, applications: any ApplicationCapability) {
        guard !Self.appInstallInFlight else {
            FeedbackAlert.show(
                String(localized: "Installation in Progress"),
                message: String(localized: "Wait for the current installation to finish, then try again."),
            )
            return
        }
        Self.appInstallInFlight = true
        Task {
            let staged: URL, manifest: PackageManifest
            do {
                (staged, manifest) = try await withInstallProgress(String(localized: "Reading App…"), cancellable: true) {
                    let staged = try await self.session.stage(path)
                    do {
                        let manifest = try await applications.manifest(ofPackageAt: staged)
                        try Task.checkCancellation()
                        return (staged, manifest)
                    } catch {
                        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
                        throw error
                    }
                }
            } catch {
                Self.appInstallInFlight = false
                report(error)
                return
            }
            guard let presenter = activePresenter else {
                try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
                Self.appInstallInFlight = false
                return
            }
            let alert = AlertViewController(
                title: String.LocalizationValue("Install App?"),
                message: String.LocalizationValue("The system installer will install “\(manifest.displayName)” (\(manifest.bundleIdentifier)), replacing any app with the same identifier. Apps not signed for this device require AppSync Unified."),
            ) { context in
                context.addAction(title: String.LocalizationValue("Cancel")) {
                    context.dispose {
                        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
                        Self.appInstallInFlight = false
                    }
                }
                context.addAction(title: String.LocalizationValue("Install"), attribute: .accent) {
                    context.dispose {
                        Task { await self.installApp(path, staged: staged, manifest: manifest, applications: applications) }
                    }
                }
            }
            presenter.present(alert, animated: true)
        }
    }

    private func installApp(_ path: String, staged: URL, manifest: PackageManifest, applications: any ApplicationCapability) async {
        let outcome = await (try? withInstallProgress(String(localized: "Installing App…"), cancellable: false) {
            await applications.install(packageAt: staged)
        }) ?? .timedOut
        // Keep workspace and lock on timeout: installd may still be reading `staged`.
        if case .timedOut = outcome {} else {
            try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
            Self.appInstallInFlight = false
        }
        switch outcome {
        case .installed:
            Toast.show(String(localized: "App installed"))
        case .unsupported:
            reportInstallRefusal(
                path,
                message: String(localized: "Fila cannot use the system installer. Open “\(manifest.displayName)” with another installer."),
            )
        case .timedOut:
            report(NSError(domain: "ApplicationInstaller", code: -1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The installer is still working. Check Applications before trying again."),
            ]))
        case let .failed(domain, code, message):
            if outcome.isSignatureRefusal {
                reportInstallRefusal(
                    path,
                    message: String(localized: "The signature of “\(manifest.displayName)” was rejected. Install AppSync Unified on this device or open the file in TrollStore."),
                )
            } else {
                report(NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message]))
            }
        }
    }

    private func withInstallProgress<T: Sendable>(
        _ title: String, cancellable: Bool, _ operation: @escaping @MainActor () async throws -> T,
    ) async throws -> T {
        guard let presenter = activePresenter else { return try await operation() }
        return try await ProgressCard.run(
            title: title,
            message: String(localized: "Keep Fila open until this finishes."),
            cancellable: cancellable,
            from: presenter,
        ) { _ in try await operation() }
    }

    private func reportInstallRefusal(_ path: String, message: String) {
        guard let presenter = activePresenter else {
            FeedbackAlert.show(String(localized: "Cannot Install"), message: message)
            return
        }
        let alert = AlertViewController(title: String.LocalizationValue("Cannot Install"), message: .init(message)) { context in
            context.addAction(title: String.LocalizationValue("Cancel")) { context.dispose() }
            context.addAction(title: String.LocalizationValue("Open With…"), attribute: .accent) {
                context.dispose { self.share([path]) }
            }
        }
        presenter.present(alert, animated: true)
    }
}
