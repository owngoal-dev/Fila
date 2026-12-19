import AlertController
import FilaFormats
import FilaProtocol
import UIKit

extension FileActions {
    static func extractsOnTap(_ name: String) -> Bool {
        let name = name.lowercased() as NSString
        switch name.pathExtension {
        case "zip", "7z", "rar", "tar", "tgz", "txz", "tbz", "lha", "lzh", "cab": return true
        case "gz", "xz", "bz2", "zst", "lz4", "lzma": return name.deletingPathExtension.hasSuffix(".tar")
        default: return false
        }
    }

    private struct Extraction: Hashable {
        let archive: String
        let members: [ArchiveSelection]?
        let destination: String
    }

    private static var extracting: Set<Extraction> = []

    func extract(
        _ archive: String,
        members: [ArchiveSelection]? = nil,
        into destination: String? = nil,
        estimate: ArchiveSpaceEstimate? = nil,
        encrypted: Bool = false,
        password: String? = nil,
        keepingAlive owner: (AnyObject & Sendable)? = nil,
    ) {
        let destination = destination ?? (archive as NSString).deletingLastPathComponent
        let extraction = Extraction(archive: archive, members: members, destination: destination)
        guard !Self.extracting.contains(extraction) else { return }
        if encrypted, password == nil {
            return promptArchivePassword { [self] password in
                extract(archive, members: members, into: destination, estimate: estimate, password: password, keepingAlive: owner)
            }
        }
        presenter?.setEditing(false, animated: true)
        let center = session.operations
        Self.extracting.insert(extraction)
        Task {
            do {
                if let estimate, let warning = try? await spaceWarning(for: estimate, at: destination) {
                    Self.extracting.remove(extraction)
                    return confirmLowSpace(warning) { [self] in
                        extract(archive, members: members, into: destination, password: password, keepingAlive: owner)
                    }
                }
                _ = try await center.startJob(
                    JobRequest(
                        kind: .extract,
                        sources: [archive],
                        destination: destination,
                        archive: ArchiveOptions(password: password, members: members, organizeExtraction: true),
                    ),
                    kind: .extract,
                    title: OperationCenter.Kind.extract.runningTitle,
                    subtitle: OperationCenter.describe([archive], destination: destination),
                    feedback: .successOnly,
                ) { [self] outcome in
                    Self.extracting.remove(extraction)
                    switch outcome.code {
                    case .success, .cancelled: break
                    case .wrongPassword:
                        promptArchivePassword { [self] password in
                            extract(archive, members: members, into: destination, password: password, keepingAlive: owner)
                        }
                    default: report(outcome)
                    }
                }
            } catch {
                Self.extracting.remove(extraction)
                report(error)
            }
        }
    }

    func promptArchivePassword(_ handler: @escaping (String) -> Void) {
        let presentPrompt: @MainActor (UIViewController) -> Void = { presenter in
            let alert = AlertInputViewController(
                title: String.LocalizationValue("Enter Password"),
                message: String.LocalizationValue("This archive is encrypted. Enter its password to extract."),
                placeholder: String.LocalizationValue("Password"),
                text: "",
                doneButtonText: String.LocalizationValue("Extract"),
            ) { password in
                if !password.isEmpty { handler(password) }
            }
            Self.concealEntry(in: alert)
            presenter.present(alert, animated: true)
        }
        if let presenter = activePresenter, presenter.viewIfLoaded?.window != nil,
           presenter.presentedViewController == nil, presenter.transitionCoordinator == nil {
            presentPrompt(presenter)
        } else {
            TopPresenter.whenReady(presentPrompt)
        }
    }

    private static func concealEntry(in alert: UIViewController) {
        var pending = alert.children.compactMap(\.viewIfLoaded)
        while let view = pending.popLast() {
            if let field = view as? UITextField {
                field.isSecureTextEntry = true
                field.textContentType = .password
                field.autocorrectionType = .no
                field.spellCheckingType = .no
                return
            }
            pending.append(contentsOf: view.subviews)
        }
    }

    private func spaceWarning(for estimate: ArchiveSpaceEstimate, at destination: String) async throws -> String? {
        let available = try await availableSpace(at: destination)
        guard estimate.needsWarning(availableByteCount: available) else { return nil }
        return estimate.hasUnknownSize
            ? String(localized: "This archive does not list a size for every item. Check free space before extracting.")
            : String(
                format: String(localized: "These items need %1$@, which is more than %2$@ of the %3$@ free here."),
                FilePresentation.byteLabel(estimate.byteCount),
                ArchiveSpaceEstimate.warningFraction.formatted(.percent),
                FilePresentation.byteLabel(available),
            )
    }

    private func confirmLowSpace(_ message: String, extract: @escaping () -> Void) {
        guard let presenter = activePresenter else { return }
        let alert = AlertViewController(title: String.LocalizationValue("Low Storage Space"), message: .init(message)) { context in
            context.addAction(title: String.LocalizationValue("Close")) { context.dispose() }
            context.addAction(title: String.LocalizationValue("Extract"), attribute: .accent) { context.dispose { extract() } }
        }
        presenter.present(alert, animated: true)
    }

    private func availableSpace(at destination: String) async throws -> Int64 {
        guard destination.hasPrefix("/") else { throw FilaFailure(code: .invalidRequest, path: destination) }
        var path = destination
        while true {
            do {
                return try await session.perform(retryOnDisconnect: true) { [path] in
                    try await $0.volumeInfo(for: path).availableByteCount
                }
            } catch let failure as FilaFailure where failure.systemError == ENOENT && path != "/" {
                path = (path as NSString).deletingLastPathComponent
            }
        }
    }
}
