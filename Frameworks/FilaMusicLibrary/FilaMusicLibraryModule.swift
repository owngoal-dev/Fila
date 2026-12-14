import FilaCore
import Foundation
import UIKit

@objc(FilaMusicLibraryModule)
public final class FilaMusicLibraryModule: NSObject, BackendModule {
    private var backend: MusicLibraryBackend?
    private var local: LocalFileBackend?

    override public required init() {
        super.init()
    }

    public func register(with registration: BackendRegistration) throws {
        try registration.route(.musicLibrary) { [weak self] location in
            guard location.isRoot, let self, let backend else { return nil }
            return MusicLibraryViewController(backend: backend, local: local)
        }
        registration.backends { [weak self] resolver in
            let backend = MusicLibraryBackend()
            let local = resolver.backend(LocalFileBackend.identifier) as? LocalFileBackend
            backend.files = local.map { ShellMusicFiles(access: $0.access) }
            self?.local = local
            self?.backend = backend
            return [backend]
        }
    }
}

@MainActor
final class ShellMusicFiles: MusicLibraryFiles {
    let access: any LocalFileAccess

    init(access: any LocalFileAccess) { self.access = access }

    private var shell: any BackendShell {
        get throws {
            guard let shell = BackendScreens.shell else { throw MusicShellMissing() }
            return shell
        }
    }

    func stage(_ path: String) async throws -> URL { try await shell.stage(path) }
    func copy(_ source: URL, into directory: String, subtitle: String) async throws { try await shell.copy(source, into: directory, subtitle: subtitle) }
    func delete(_ path: String, subtitle: String) async throws { try await shell.delete(path, subtitle: subtitle) }

    struct MusicShellMissing: Error {}
}
