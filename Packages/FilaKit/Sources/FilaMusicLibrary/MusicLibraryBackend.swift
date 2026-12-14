import FilaBackendKit
import FilaClient
import FilaLog
import Foundation

public protocol MusicLibraryFiles: Sendable {
    var access: any LocalFileAccess { get }
    func stage(_ path: String) async throws -> URL
    func copy(_ source: URL, into directory: String, subtitle: String) async throws
    func delete(_ path: String, subtitle: String) async throws
}

@MainActor
public final class MusicLibraryBackend: Backend {
    public nonisolated static let libraryDirectory = "/var/mobile/Media/iTunes_Control"

    public let id = BackendID.musicLibrary
    public let root: BackendRoot
    private let libraryExists: () -> Bool
    public var files: (any MusicLibraryFiles)?
    private var subscribers: [UUID: AsyncStream<BackendSidebar>.Continuation] = [:]
    private var changeSubscribers: [UUID: AsyncStream<Void>.Continuation] = [:]

    nonisolated static var bundle: Bundle { Bundle(for: MusicLibraryBackend.self) }

    public init(libraryExists: @escaping () -> Bool = {
        FileManager.default.fileExists(atPath: MusicLibraryBackend.libraryDirectory)
    }) {
        self.libraryExists = libraryExists
        root = BackendRoot(
            location: .root(of: .musicLibrary),
            kind: .catalog,
            displayName: String(localized: "Music", bundle: MusicLibraryBackend.bundle),
            artworkName: "music",
        )
    }

    public func sidebarUpdates() -> AsyncStream<BackendSidebar> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            subscribers[token] = continuation
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.subscribers[token] = nil } }
            continuation.yield(sidebar())
        }
    }

    public func sidebar() -> BackendSidebar {
        guard libraryExists() else { return .empty }
        return BackendSidebar(places: [SidebarRow(id: "root", location: root.location, path: nil, kind: .root)])
    }

    public func libraryChanged() {
        for continuation in changeSubscribers.values { continuation.yield(()) }
    }

    public func changes() -> AsyncStream<Void> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            changeSubscribers[token] = continuation
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.changeSubscribers[token] = nil } }
            continuation.yield(())
        }
    }
}
