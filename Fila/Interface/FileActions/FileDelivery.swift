import FilaBackendKit
import FilaBackendUI
import FilaClient
import FilaProtocol
import UIKit

extension FileReference {
    @MainActor
    init(_ location: FileLocation) {
        let local = FileSession.shared.local
        self = location.backend == local.id ? .local(local.absolutePath(location.path)) : .remote(location)
    }
}

@MainActor
enum FileDelivery {
    @discardableResult
    static func deliver(_ items: [FileReference], into folder: FileReference, mode: TransferMode, from presenter: UIViewController?) async -> Bool {
        var paths: [String] = []
        var shares: [BackendID: [FileLocation]] = [:]
        for item in items {
            switch item {
            case let .local(path): paths.append(path)
            case let .remote(location): shares[location.backend, default: []].append(location)
            }
        }
        if !paths.isEmpty, await !deliver(localPaths: paths, into: folder, mode: mode, from: presenter) { return false }
        for locations in shares.values {
            guard await deliver(locations, into: folder, mode: mode, from: presenter) else { return false }
        }
        return true
    }

    private static func deliver(localPaths paths: [String], into folder: FileReference, mode: TransferMode, from presenter: UIViewController?) async -> Bool {
        switch folder {
        case let .local(directory):
            await native(JobRequest(kind: mode == .move ? .move : .copy, sources: paths, destination: directory), from: presenter)
        case let .remote(destination):
            await transfer(mode: mode, from: presenter) { await $0.transfer(localPaths: paths, into: destination, mode: mode, policy: $1) }
        }
    }

    private static func deliver(_ sources: [FileLocation], into folder: FileReference, mode: TransferMode, from presenter: UIViewController?) async -> Bool {
        let destination: FileLocation
        switch folder {
        case let .remote(location):
            destination = location
        case let .local(directory):
            let local = FileSession.shared.local
            guard let path = local.servicePath(forAbsolute: directory) else {
                report(FilaFailure(code: .invalidRequest, path: directory), mode: mode, batch: false)
                return false
            }
            destination = FileLocation(backend: local.id, path: path)
        }
        return await transfer(mode: mode, from: presenter) { await $0.transfer(sources, into: destination, mode: mode, policy: $1) }
    }

    static func save(_ item: FileLocation, as name: String, into directory: String, from presenter: UIViewController) async {
        let local = FileSession.shared.local
        guard let path = local.servicePath(forAbsolute: directory) else {
            return report(FilaFailure(code: .invalidRequest, path: directory), mode: .copy, batch: false)
        }
        let folder = FileLocation(backend: local.id, path: path)
        guard await transfer(mode: .copy, from: presenter, {
            await $0.transfer([item], into: folder, mode: .copy, policy: $1, fileName: name)
        }) else { return }
        Toast.show(String(localized: "Saved “\(name)”"))
    }

    static func importFiles(
        count: Int,
        into target: FileReference,
        from presenter: UIViewController,
        prepare: @escaping @MainActor (_ index: Int, _ workspace: URL) async throws -> URL,
    ) async {
        do {
            for index in 0 ..< count {
                let workspace = try await FileSession.shared.makeTemporaryDirectory()
                defer { try? FileManager.default.removeItem(at: workspace) }
                let file = try await ProgressCard.run(
                    title: String(localized: "Preparing…"),
                    message: String(localized: "Loading the selected file for import."),
                    cancellable: true,
                    from: presenter,
                ) { _ in try await prepare(index, workspace) }
                guard await deliver([.local(file.path)], into: target, mode: .copy, from: presenter) else { return }
            }
        } catch {
            reportImport(error)
        }
    }

    static func reportImport(_ error: Error) {
        guard (error as? FilaFailure)?.code != .cancelled, !(error is CancellationError) else { return }
        FeedbackAlert.show(String(localized: "Import Failed"), message: FailureMessage.text(for: error))
    }

    private static func native(_ request: JobRequest, from presenter: UIViewController?) async -> Bool {
        let center = FileSession.shared.operations
        let kind: OperationCenter.Kind = request.kind == .move ? .move : .copy
        let subtitle = OperationCenter.describe(request.sources, destination: request.destination)
        var outcome: FilaFailure
        do {
            outcome = try await center.awaitJob(request, kind: kind, subtitle: subtitle, feedback: .silent)
            if outcome.systemError == EEXIST, !request.overwrite {
                guard await confirmReplacement(
                    String(localized: "Items with the same names will be replaced, not moved to the trash. This cannot be undone. Non-empty folders cannot be replaced."),
                    from: presenter,
                ) else { return false }
                var replacement = request
                replacement.overwrite = true
                outcome = try await center.awaitJob(replacement, kind: kind, subtitle: subtitle, feedback: .silent)
            }
        } catch let failure as FilaFailure {
            outcome = failure
        } catch {
            outcome = FilaFailure(code: .operationFailed)
        }
        guard outcome.code != .success else { return true }
        if outcome.code != .cancelled {
            report(outcome, mode: request.kind == .move ? .move : .copy, batch: request.sources.count > 1)
        }
        return false
    }

    private static func transfer(
        mode: TransferMode,
        from presenter: UIViewController?,
        _ run: (OperationCenter, PublishPolicy) async -> TransferOutcome,
    ) async -> Bool {
        let center = FileSession.shared.operations
        var outcome = await run(center, .failIfExists)
        if case WriteFailure.alreadyExists? = outcome.failure, await confirmReplacement(
            String(localized: "Files with the same names will be replaced; this cannot be undone. Folders with the same names are merged, and what they already hold is kept."),
            from: presenter,
        ) {
            outcome = await run(center, .replace)
        }
        guard let failure = outcome.failure else { return true }
        if !outcome.wasCancelled {
            report(failure, mode: mode, batch: outcome.publishedFiles > 0 || failure is TransferShortfall)
        }
        return false
    }

    private static func report(_ failure: Error, mode: TransferMode, batch: Bool) {
        var message = FailureMessage.text(for: failure)
        if let path = (failure as? FilaFailure)?.path { message += "\n\n" + path }
        if batch {
            message += "\n\n" + String(localized: "Check the source and destination folders before trying again. Some items may already have been transferred.")
        }
        FeedbackAlert.show(
            mode == .move ? String(localized: "Unable to Move Items") : String(localized: "Unable to Copy Items"),
            message: message,
        )
    }

    private static func confirmReplacement(_ message: String, from presenter: UIViewController?) async -> Bool {
        guard let presenter, presenter.viewIfLoaded?.window != nil else { return false }
        var ancestor: UIViewController? = presenter
        while let controller = ancestor {
            guard controller.presentedViewController == nil, !controller.isBeingDismissed else { return false }
            ancestor = controller.parent
        }
        return await CardQuestion.ask(whenGone: false, from: presenter) { reply in
            let alert = UIAlertController(
                title: String(localized: "Replace Existing Items?"),
                message: message,
                preferredStyle: .alert,
            )
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in reply(false) })
            alert.addAction(UIAlertAction(title: String(localized: "Replace"), style: .destructive) { _ in reply(true) })
            return alert
        }
    }
}
