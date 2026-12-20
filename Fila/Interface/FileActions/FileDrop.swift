import AlertController
import FilaBackendKit
import FilaBackendUI
import FilaProtocol
import UIKit
import UniformTypeIdentifiers

@MainActor
enum FileDrop {
    static func receive(_ items: [UIDragItem], into folder: FileReference, from presenter: UIViewController) {
        let dragged = FileReference.dragged(items).filter { !$0.isAlreadyIn(folder) }
        let arrivals = Arrivals(items, conformingTo: [.data])
        Task {
            defer { arrivals.release() }
            if !dragged.isEmpty {
                guard let mode = await askCopyOrMove(into: folder, from: presenter),
                      await FileDelivery.deliver(dragged, into: folder, mode: mode, from: presenter)
                else { return }
            }
            await FileDelivery.importFiles(count: arrivals.files.count, into: folder, from: presenter) { index, _ in
                try await arrivals.files[index]()
            }
        }
    }

    static func receiveFiles(
        _ items: [UIDragItem],
        conformingTo types: [UTType],
        from presenter: UIViewController,
        _ receive: @escaping @MainActor ([String]) async -> Void,
    ) {
        var paths: [String] = []
        var shares: [BackendID: [FileLocation]] = [:]
        for file in FileReference.dragged(items) where file.isFile(of: types) {
            switch file {
            case let .local(path): paths.append(path)
            case let .remote(location): shares[location.backend, default: []].append(location)
            }
        }
        let arrivals = Arrivals(items, conformingTo: types, reserving: !shares.isEmpty)
        guard !paths.isEmpty || !shares.isEmpty || !arrivals.files.isEmpty else { return }
        Task {
            defer { arrivals.release() }
            do {
                let fetched = try await ProgressCard.run(
                    title: String(localized: "Preparing…"),
                    message: String(localized: "Loading the selected file for import."),
                    cancellable: true,
                    from: presenter,
                ) { _ in
                    var fetched: [String] = []
                    for locations in shares.values {
                        let folder = try arrivals.folder()
                        try await fetch(locations, into: folder)
                        fetched += locations.map { folder.appendingPathComponent($0.path.name ?? "").path }
                    }
                    for file in arrivals.files { try await fetched.append(file().path) }
                    return fetched
                }
                await receive(paths + fetched)
            } catch {
                FileDelivery.reportImport(error)
            }
        }
    }

    private static func fetch(_ locations: [FileLocation], into folder: URL) async throws {
        let outcome = await FileSession.shared.operations.transfer(
            locations, intoLocalDirectory: folder.path, mode: .copy, policy: .failIfExists,
        )
        if let failure = outcome.failure { throw outcome.wasCancelled ? CancellationError() : failure }
    }

    private static func askCopyOrMove(into folder: FileReference, from presenter: UIViewController) async -> TransferMode? {
        await CardQuestion.ask(whenGone: nil, from: presenter) { reply in
            let alert = AlertViewController(
                title: .init(folder.name),
                message: String.LocalizationValue("Copy keeps the originals. Move takes them out of their current folder."),
            ) { context in
                context.allowSimpleDispose()
                context.addAction(title: String.LocalizationValue("Move Here"), attribute: .accent) { reply(context, TransferMode.move) }
                context.addAction(title: String.LocalizationValue("Copy Here"), attribute: .accent) { reply(context, TransferMode.copy) }
                context.addAction(title: String.LocalizationValue("Cancel")) { reply(context, nil) }
            }
            alert.shouldDismissWhenTappedAround = true
            return alert
        }
    }

    @MainActor
    private final class Arrivals {
        private let workspace: Result<URL, Error>
        private var folders = 0
        private(set) var files: [@Sendable () async throws -> URL] = []

        init(_ items: [UIDragItem], conformingTo types: [UTType], reserving: Bool = false) {
            let providers = items.filter { $0.localObject == nil && $0.itemProvider.fileTypeIdentifier(conformingTo: types) != nil }
                .map(\.itemProvider)
            workspace = providers.isEmpty && !reserving
                ? .failure(FilaFailure(errno: EINVAL))
                : Result { try Self.makeWorkspace() }
            files = providers.map { provider in
                do { return try FileImport.item(provider, conformingTo: types, into: folder()) } catch { return { throw error } }
            }
        }

        private static func makeWorkspace() throws -> URL {
            do {
                return try FileSession.shared.makeTemporaryDirectoryNow()
            } catch let failure as FilaFailure where failure.systemError == EAGAIN {
                let fallback = FileManager.default.temporaryDirectory
                    .resolvingSymlinksInPath()
                    .appendingPathComponent("wiki.qaq.fila-drop-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                return fallback
            }
        }

        func folder() throws -> URL {
            folders += 1
            let folder = try workspace.get().appendingPathComponent(String(folders))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            return folder
        }

        func release() {
            files = []
            if case let .success(workspace) = workspace { try? FileManager.default.removeItem(at: workspace) }
        }
    }
}
