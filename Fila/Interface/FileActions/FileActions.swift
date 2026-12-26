import FilaBackendUI
import FilaClient
import FilaFormats
import FilaLog
import FilaProtocol
import FilaTerminal
import UIKit

@MainActor
protocol RemovalTracking: AnyObject {
    func removalWillStart(_ paths: [String])
    func removalDidEnd(_ paths: [String])
}

@MainActor
final class FileActions {
    weak var presenter: UIViewController?
    private let directory: String
    let didRemove: () -> Void
    weak var removals: RemovalTracking?
    var session: FileSession { .shared }

    init(
        presenter: UIViewController,
        directory: String,
        removals: RemovalTracking? = nil,
        didRemove: @escaping () -> Void = {},
    ) {
        self.presenter = presenter
        self.directory = directory
        self.removals = removals
        self.didRemove = didRemove
    }

    static var deleteTitle: String {
        movesToTrash ? String(localized: "Move to Trash") : String(localized: "Delete Permanently")
    }

    static var movesToTrash: Bool { AppPreferences.shared.usesTrash && backendHasTrash }

    static var backendHasTrash: Bool {
        if case .local(reach: .container) = FileSession.shared.hello?.backend { return false }
        return true
    }

    static func isTrash(_ directory: String) -> Bool {
        normalizedTrash().map { normalized(directory) == $0 } ?? false
    }

    static func isInTrash(_ path: String) -> Bool {
        isTrash((path as NSString).deletingLastPathComponent)
    }

    static func isTrashDestination(_ directory: String) -> Bool {
        guard let base = normalizedTrash() else { return false }
        let candidate = normalized(directory)
        return candidate == base || FilaGuard.isAncestor(base, of: candidate)
    }

    private static var normalizedTrashCache: (path: String, normalized: String)?

    private static func normalized(_ path: String) -> String {
        let parent = ((path as NSString).deletingLastPathComponent as NSString).resolvingSymlinksInPath
        let resolved = (parent as NSString).appendingPathComponent((path as NSString).lastPathComponent)
        return resolved.hasPrefix("/private/") ? String(resolved.dropFirst("/private".count)) : resolved
    }

    private static func normalizedTrash() -> String? {
        guard let trash = FileSession.shared.trashDirectory else { return nil }
        if let cached = normalizedTrashCache, cached.path == trash { return cached.normalized }
        let value = normalized(trash)
        normalizedTrashCache = (trash, value)
        return value
    }

    func menuElements(
        for path: String,
        node: FileNode,
        additional: [UIMenuElement] = [],
        trailing: [UIMenuElement] = [],
        includesProperties: Bool = true,
        offersExtraction: Bool = true,
        select: (() -> Void)? = nil,
        preview: (() -> Void)? = nil,
        confirm: @escaping (@escaping () -> Void) -> Void = { $0() },
    ) -> [UIMenuElement] {
        if Self.isInTrash(path) {
            return trashMenuElements(for: path, additional: additional, trailing: trailing, includesProperties: includesProperties, confirm: confirm)
        }
        let run: [UIMenuElement] = SystemCapabilities.runsPrograms && Self.canRun(node) ? [UIMenu(
            title: String(localized: "Run"),
            image: UIImage(systemName: "play"),
            children: [
                runAction(path, user: .root, title: String(localized: "Run as root"), confirm: confirm),
                runAction(path, user: .mobile, title: String(localized: "Run as mobile"), confirm: confirm),
            ],
        )] : []
        let properties: [UIMenuElement] = includesProperties ? [
            UIAction(title: String(localized: "Properties"), image: UIImage(systemName: "info.circle")) { [self] _ in showProperties(path) },
        ] : []
        let install = installAction(path, node: node, confirm: confirm).map { [$0] } ?? []
        let selection: [UIMenuElement] = select.map { choose in
            [UIAction(title: String(localized: "Select"), image: UIImage(systemName: "checkmark.circle")) { _ in confirm(choose) }]
        } ?? []
        let isArchive = !node.isNavigable && FileFormat.detect(head: Data(), name: node.name) == .archive
        let previewActions: [UIMenuElement] = isArchive
            ? preview.map { open in
                [UIAction(title: String(localized: "Preview"), image: UIImage(systemName: "eye")) { _ in confirm(open) }]
            } ?? []
            : []
        let extraction: [UIMenuElement] = isArchive && offersExtraction ? [
            UIAction(title: String(localized: "Extract"), image: UIImage(systemName: OperationCenter.Kind.extract.symbol)) { [self] _ in
                confirm { self.extract(path) }
            },
        ] : []
        let inspection = selection + previewActions + extraction + properties
        let copy = UIMenu(
            title: String(localized: "Copy"),
            image: UIImage(systemName: "doc.on.doc"),
            children: [
                UIAction(title: String(localized: "File"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    confirm { FileClipboard.shared.take([path], cut: false) }
                },
                UIAction(title: String(localized: "File Name"), image: UIImage(systemName: "textformat")) { _ in
                    UIPasteboard.general.string = (path as NSString).lastPathComponent
                    Toast.show(String(localized: "Copied"))
                },
                UIAction(title: String(localized: "Path"), image: UIImage(systemName: "text.quote")) { _ in
                    UIPasteboard.general.string = path
                    Toast.show(String(localized: "Copied"))
                },
            ],
        )
        let operations: [UIMenuElement] = [
            copy,
            UIAction(title: String(localized: "Move"), image: UIImage(systemName: "scissors")) { _ in
                confirm { FileClipboard.shared.take([path], cut: true) }
            },
            UIAction(title: String(localized: "Rename…"), image: UIImage(systemName: "pencil")) { [self] _ in
                confirm { self.promptRename(path) }
            },
            compressAction(paths: { [path] }, confirm: confirm),
        ]
        let shareSheet: [UIMenuElement] = node.isShareable ? [
            UIAction(title: String(localized: "Open With…"), image: UIImage(systemName: "square.and.arrow.up")) { [self] _ in
                confirm { self.share([path]) }
            },
        ] : []
        let opening: [UIMenuElement] = shareSheet + run + install
        let destructive: [UIMenuElement] = [
            UIAction(title: Self.deleteTitle, image: UIImage(systemName: "trash"), attributes: .destructive) { [self] _ in
                confirm { self.delete([path]) }
            },
        ]
        return FilaMenu.groups(additional, inspection, operations, opening, trailing, destructive)
    }

    private func trashMenuElements(
        for path: String,
        additional: [UIMenuElement],
        trailing: [UIMenuElement],
        includesProperties: Bool,
        confirm: @escaping (@escaping () -> Void) -> Void,
    ) -> [UIMenuElement] {
        var actions: [UIMenuElement] = [
            UIAction(title: String(localized: "Put Back"), image: UIImage(systemName: "arrow.uturn.backward")) { [self] _ in
                confirm { self.putBack([path]) }
            },
        ]
        if includesProperties {
            actions.append(UIAction(title: String(localized: "Properties"), image: UIImage(systemName: "info.circle")) { [self] _ in
                showProperties(path)
            })
        }
        return FilaMenu.groups(additional, actions, trailing, [
            UIAction(title: String(localized: "Delete Permanently"), image: UIImage(systemName: "trash"), attributes: .destructive) { [self] _ in
                confirm { self.delete([path], permanently: true) }
            },
        ])
    }

    func putBack(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        presenter?.setEditing(false, animated: true)
        removals?.removalWillStart(paths)
        Task {
            let outcome: Error?
            do {
                try await session.operations.putBack(trashed: paths)
                outcome = nil
            } catch { outcome = error }
            removals?.removalDidEnd(paths)
            switch outcome {
            case let failure as FilaFailure where failure.systemError == ENOATTR:
                let name = failure.path.map { ($0 as NSString).lastPathComponent } ?? ""
                let title = String(localized: "Cannot Put Back")
                let message = String(localized: "The original location of “\(name)” is unknown. It can only be deleted permanently.")
                if let activePresenter {
                    activePresenter.presentMessage(title, message: message)
                } else {
                    FeedbackAlert.show(title, message: message)
                }
            case let error?: report(error)
            case nil: break
            }
            didRemove()
        }
    }

    // MARK: - Delete

    func emptyTrash() {
        guard Self.backendHasTrash, let trashPath = session.trashDirectory else { return }
        Task {
            var paths: [String] = []
            do {
                for try await page in DirectoryReader.pages(in: trashPath, session: session) {
                    for node in page {
                        let path = trashPath == "/" ? "/" + node.name : trashPath + "/" + node.name
                        paths.append(path)
                    }
                }
            } catch let failure as FilaFailure where failure.code == .notFound || failure.systemError == ENOENT {
                paths = []
            } catch {
                report(error)
                return
            }
            guard !paths.isEmpty else {
                session.refreshTrashState()
                Toast.show(String(localized: "Trash Is Empty"))
                return
            }
            delete(paths, permanently: true)
        }
    }

    func delete(_ paths: [String], permanently: Bool = false) {
        guard !paths.isEmpty else { return }
        if Self.movesToTrash, !permanently, !paths.allSatisfy(Self.isInTrash) {
            startDelete(paths, useTrash: true)
        } else if let presenter = activePresenter {
            PermanentDeleteConfirmation.present(
                from: presenter,
                title: String(localized: "Delete Permanently?"),
                message: String(localized: "\(paths.count) items will be deleted and cannot be recovered."),
            ) { self.startDelete(paths) }
        }
    }

    private func startDelete(_ paths: [String], useTrash: Bool = false) {
        if !useTrash {
            FilaLog.info("permanent delete of \(paths.count) item(s)")
            for path in paths { FilaLog.verbose("permanent delete: \(path)") }
        }
        presenter?.setEditing(false, animated: true)
        removals?.removalWillStart(paths)
        Task {
            let result: Result<FilaFailure, Error>
            do {
                let outcome: FilaFailure
                if useTrash {
                    outcome = try await session.operations.trash(paths, feedback: .successOnly)
                } else {
                    outcome = try await session.operations.awaitJob(
                        JobRequest(kind: .delete, sources: paths, useTrash: false),
                        kind: .delete,
                        subtitle: OperationCenter.describe(paths, destination: nil),
                        feedback: .successOnly
                    )
                }
                result = .success(outcome)
            } catch { result = .failure(error) }
            removals?.removalDidEnd(paths)
            switch result {
            case let .success(outcome):
                if outcome.code == .success {
                    didRemove()
                } else if outcome.code != .cancelled {
                    reportDeleteFailure(outcome, paths: paths, useTrash: useTrash)
                }
            case let .failure(failure as FilaFailure):
                reportDeleteFailure(failure, paths: paths, useTrash: useTrash)
            case let .failure(error):
                report(error)
            }
        }
    }

    private func reportDeleteFailure(_ failure: FilaFailure, paths: [String], useTrash: Bool) {
        guard failure.code != .success, failure.code != .cancelled else { return }
        guard useTrash, Self.trashIsUnwritable(failure), let presenter = activePresenter else { return report(failure) }
        PermanentDeleteConfirmation.present(
            from: presenter,
            title: String(localized: "Cannot Move to Trash"),
            message: String(localized: "The trash cannot be written to. Permanently delete the selected items still at their original paths? Items already in the trash will stay there. This cannot be undone."),
        ) { self.deleteRemainingItems(at: paths) }
    }

    private static func trashIsUnwritable(_ failure: FilaFailure) -> Bool {
        switch failure.systemError {
        case EROFS: true
        case EACCES, EPERM: failure.path.map { ($0 as NSString).lastPathComponent } == FilaTrash.directoryName
        default: false
        }
    }

    private func deleteRemainingItems(at paths: [String]) {
        Task {
            do {
                var remaining: [String] = []
                for path in paths {
                    do {
                        _ = try await session.perform { try await $0.details(of: path) }
                        remaining.append(path)
                    } catch let failure as FilaFailure where failure.code == .notFound || failure.systemError == ENOENT {
                        continue
                    }
                }
                guard !remaining.isEmpty else { didRemove(); return }
                startDelete(remaining)
            } catch { report(error) }
        }
    }

    // MARK: - Run & Terminal

    private static func canRun(_ node: FileNode) -> Bool {
        node.kind == .regular && node.mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0
    }

    private func runAction(
        _ path: String, user: TerminalUser, title: String, confirm: @escaping (@escaping () -> Void) -> Void,
    ) -> UIAction {
        UIAction(title: title, attributes: user == .root ? .destructive : []) { [self] _ in
            confirm { self.openTerminal(.executable(path: path), user: user) }
        }
    }

    @discardableResult
    func openTerminal(
        _ program: TerminalProgram,
        user: TerminalUser,
        onProcessExit: (@MainActor @Sendable () -> Void)? = nil,
    ) -> Bool {
        guard let presenter = activePresenter, let access = session.terminalAccess else { return false }
        let terminal = TerminalViewController(
            program: program,
            user: user,
            redirectsScriptInterpreter: AppPreferences.shared.redirectsScriptInterpreters,
            link: access,
            onProcessExit: onProcessExit,
        )
        let screen = PathBarView.Crumb(title: terminal.title ?? "", icon: UIImage(systemName: "terminal"))
        switch program {
        case let .executable(path), let .installPackage(path):
            terminal.decorationSource = LocalPathDecoration(
                path: path,
                icon: FilePresentation.image(kind: .regular, name: (path as NSString).lastPathComponent),
                screen: screen,
            )
        case let .loginShell(workingDirectory):
            if let workingDirectory {
                terminal.decorationSource = LocalPathDecoration(directory: workingDirectory, screen: screen)
            }
        }
        if let navigation = presenter.navigationController {
            navigation.pushViewController(terminal, animated: true)
        } else if let shell = presenter.shell {
            shell.push(terminal)
        } else {
            return false
        }
        return true
    }

    // MARK: - Properties, Rename, Compress, Share

    func showProperties(_ path: String) {
        Task {
            do {
                let details = try await session.perform(retryOnDisconnect: true) { try await $0.details(of: path) }
                activePresenter?.presentAsSheet(UINavigationController(
                    rootViewController: PropertiesViewController(details: details, link: session.link),
                ))
            } catch { report(error) }
        }
    }

    static func isItemName(_ name: String) -> Bool { FilaGuard.isComponent(name) }

    static func refuseName(_ name: String) {
        FeedbackAlert.show(
            String(localized: "Invalid Name"),
            message: name.isEmpty
                ? String(localized: "A name cannot be empty. Enter a name for the item.")
                : String(localized: "“\(name)” is not a valid name. Enter a name without slashes, and do not use “.” or “..”."),
        )
    }

    func promptRename(_ path: String) {
        guard let presenter = activePresenter else { return }
        // NSString avoids URL NFD decomposition; compare by Unicode scalars so normalization renames run.
        let current = (path as NSString).lastPathComponent
        let alert = UIAlertController.input(
            title: String(localized: "Rename"),
            message: String(localized: "Enter a new name. The item stays in the same folder."),
            placeholder: String(localized: "New name"),
            text: current,
            confirmTitle: String(localized: "Rename"),
            literal: true,
        ) { name in
            guard !name.unicodeScalars.elementsEqual(current.unicodeScalars) else { return }
            guard Self.isItemName(name) else { return Self.refuseName(name) }
            let dest = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
            self.rename(path, to: dest, replacingExisting: false)
        }
        presenter.present(alert, animated: true)
    }

    private func rename(_ source: String, to destination: String, replacingExisting: Bool) {
        Task {
            do {
                try await withSourceLocked {
                    try await session.perform { try await $0.rename(source, to: destination, exclusive: !replacingExisting) }
                }
                session.local.invalidate([directory])
                NotificationCenter.default.post(name: .filaJobFinished, object: [directory])
                didRemove()
            } catch let failure as FilaFailure where failure.systemError == EEXIST && !replacingExisting {
                confirmDestruction(
                    title: URL(fileURLWithPath: destination).lastPathComponent,
                    message: String(localized: "An item with this name already exists. Replacing it cannot be undone — the replaced item does not go to the trash."),
                    confirm: String(localized: "Replace"),
                ) { self.rename(source, to: destination, replacingExisting: true) }
            } catch { report(error) }
        }
    }

    func compressAction(
        paths: @escaping () -> [String],
        confirm: @escaping (@escaping () -> Void) -> Void = { $0() },
    ) -> UIAction {
        UIAction(title: String(localized: "Compress…"), image: UIImage(systemName: "doc.zipper")) { [self] _ in
            let selection = paths()
            confirm { self.promptCompress(selection) }
        }
    }

    func promptCompress(_ paths: [String]) {
        guard !paths.isEmpty, let presenter = activePresenter else { return }
        let base = paths.count == 1 ? URL(fileURLWithPath: paths[0]).lastPathComponent : "Archive"
        let form = CompressViewController(
            suggestedName: base.isEmpty ? "Archive" : base,
            directory: directory,
            link: session.link,
        ) { [self] choice in
            let suffix = "." + choice.options.format.filenameExtension
            let stem = choice.name.hasSuffix(suffix) ? String(choice.name.dropLast(suffix.count)) : choice.name
            compress(paths, stem: stem, into: choice.directory, options: choice.options)
        }
        presenter.presentAsSheet(UINavigationController(rootViewController: form))
    }

    func compress(_ paths: [String], stem: String, into directory: String, options: ArchiveOptions) {
        guard !paths.isEmpty else { return }
        presenter?.setEditing(false, animated: true)
        let center = session.operations
        Task {
            do {
                let destination = try await freePath(base: stem, extension: options.format.filenameExtension, in: directory)
                let request = JobRequest(kind: .compress, sources: paths, destination: destination, archive: options)
                _ = try await center.startJob(
                    request,
                    kind: .compress,
                    title: OperationCenter.Kind.compress.runningTitle,
                    subtitle: OperationCenter.describe(paths, destination: directory),
                )
            } catch { report(error) }
        }
    }

    func share(_ paths: [String]) {
        guard let first = paths.first else { return }
        presenter?.setEditing(false, animated: true)
        Task {
            do {
                let url = try await session.stage(first)
                let directory = url.deletingLastPathComponent()
                guard let presenter = activePresenter else {
                    try? FileManager.default.removeItem(at: directory)
                    return
                }
                let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                sheet.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: directory) }
                presenter.anchor(sheet, to: presenter.view)
                presenter.present(sheet, animated: true)
            } catch { report(error) }
        }
    }

    // MARK: - Helpers

    func withSourceLocked<T>(_ body: () async throws -> T) async rethrows -> T {
        let presenter = presenter
        let enabled = presenter?.view.isUserInteractionEnabled ?? true
        let buttons = (presenter?.navigationItem.rightBarButtonItems ?? []).map { ($0, $0.isEnabled) }
        presenter?.view.endEditing(true)
        presenter?.view.isUserInteractionEnabled = false
        buttons.forEach { $0.0.isEnabled = false }
        defer {
            presenter?.view.isUserInteractionEnabled = enabled
            buttons.forEach { $0.0.isEnabled = $0.1 }
        }
        return try await body()
    }

    var activePresenter: UIViewController? {
        guard let presenter, presenter.viewIfLoaded?.window != nil,
              presenter.navigationController?.topViewController === presenter else { return nil }
        var front: UIViewController = presenter
        var ancestor: UIViewController? = presenter
        while let controller = ancestor {
            guard !controller.isBeingDismissed else { return nil }
            if let presented = controller.presentedViewController {
                guard front === presenter,
                      let search = presented as? UISearchController,
                      search === presenter.navigationItem.searchController,
                      search.presentedViewController == nil, !search.isBeingDismissed else { return nil }
                front = search
            }
            ancestor = controller.parent
        }
        return front
    }

    func confirmDestruction(
        title: String,
        message: String,
        confirm: String,
        isDestructive: Bool = true,
        handler: @escaping () -> Void,
    ) {
        guard let presenter = activePresenter else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        let action = UIAlertAction(title: confirm, style: isDestructive ? .destructive : .default) { _ in handler() }
        alert.addAction(action)
        if !isDestructive { alert.preferredAction = action }
        presenter.present(alert, animated: true)
    }

    func report(_ error: Error) {
        if let failure = error as? FilaFailure, failure.code == .success || failure.code == .cancelled { return }
        if error is CancellationError { return }
        guard let presenter = activePresenter else {
            FeedbackAlert.show(String(localized: "Operation Failed"), message: FailureMessage.text(for: error))
            return
        }
        if let failure = error as? FilaFailure { presenter.report(failure); return }
        presenter.presentMessage(String(localized: "Operation Failed"), message: FailureMessage.text(for: error))
    }

    private func freePath(base: String, extension suffix: String, in directory: String) async throws -> String {
        let dot = suffix.isEmpty ? "" : ".\(suffix)"
        for index in 1 ... Int.max {
            try Task.checkCancellation()
            let name = index == 1 ? "\(base)\(dot)" : "\(base) \(index)\(dot)"
            let candidate = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(name).path
            do {
                _ = try await session.perform(retryOnDisconnect: true) { try await $0.details(of: candidate) }
            } catch let failure as FilaFailure where failure.code == .notFound {
                return candidate
            }
        }
        throw FilaFailure(code: .operationFailed, systemError: EEXIST, path: directory)
    }
}
