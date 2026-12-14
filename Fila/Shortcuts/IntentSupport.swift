import FilaClient
import FilaProtocol
import Foundation
import UIKit

enum IntentSupport {
    static let daemonWaitSeconds = 6.0
    static let textByteLimit = 1024 * 1024
    static let listEntryLimit = 10000

    static func path(_ raw: String) throws -> String {
        guard let path = FilaLink.canonical(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw IntentFailure.invalidPath(raw)
        }
        return path
    }

    static func child(of directory: String, named name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FilaGuard.isComponent(name) else { throw IntentFailure.invalidName(name) }
        return try path(directory == "/" ? "/" + name : directory + "/" + name)
    }

    @MainActor
    static func session() async throws -> FileSession {
        let session = FileSession.shared
        guard await session.ready(within: daemonWaitSeconds) != nil else { throw IntentFailure.noDaemon }
        return session
    }

    @MainActor
    static func daemon<T>(retryOnDisconnect: Bool = false, _ body: (any LocalFileAccess) async throws -> T) async throws -> T {
        let session = try await session()
        return try await mapping { try await session.perform(retryOnDisconnect: retryOnDisconnect, body) }
    }

    @MainActor
    static func details(of path: String) async throws -> FileDetails {
        try await daemon(retryOnDisconnect: true) { try await $0.details(of: path) }
    }

    @MainActor
    static func absentOrDetails(of path: String) async throws -> FileDetails? {
        let session = try await session()
        return try await mapping {
            do {
                return try await session.perform(retryOnDisconnect: true) { try await $0.details(of: path) }
            } catch let failure as FilaFailure where failure.systemError == ENOENT {
                return nil
            }
        }
    }

    static func mapping<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let failure as FilaFailure {
            throw IntentFailure.refused(failure)
        }
    }

    @MainActor
    static func job(
        _ request: JobRequest,
        kind: OperationCenter.Kind,
        subtitle: String,
        announcing directories: [String],
    ) async throws {
        let session = try await session()
        let outcome = try await mapping { try await session.operations.awaitJob(request, kind: kind, subtitle: subtitle) }
        guard outcome.code == .success else { throw IntentFailure.refused(outcome) }
        // Announce lexical directory spellings too; the daemon reports realpath spellings.
        announceChange(in: directories)
    }

    @MainActor
    static func transfer(_ source: String, into destination: String) async throws -> (source: String, destination: String, landing: String) {
        let source = try await details(of: path(source)).path
        let folder = try await details(of: path(destination))
        guard folder.node.isNavigable else { throw IntentFailure.notADirectory(folder.path) }
        let name = (source as NSString).lastPathComponent
        let landing = folder.path == "/" ? "/" + name : folder.path + "/" + name
        return (source, folder.path, landing)
    }

    static func announceChange(in directories: [String]) {
        Task { @MainActor in FileSession.shared.local.invalidate(directories) }
        NotificationCenter.default.post(name: .filaJobFinished, object: directories)
    }

    @MainActor
    static func navigate(_ verb: String, _ values: [String: String]) async throws {
        var components = URLComponents()
        components.scheme = FilaLink.scheme
        components.host = verb
        components.queryItems = values.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url, FilaLink(url) != nil else {
            throw IntentFailure.invalidPath(values["path"] ?? verb)
        }
        // On cold launch, wait briefly for the scene window to attach.
        for _ in 0 ..< 20 {
            if let root = UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController as? RootSplitViewController })
                .first
            {
                root.follow(url)
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        throw IntentFailure.noWindow
    }
}

struct IntentFailure: LocalizedError {
    let errorDescription: String?

    private init(_ message: String) { errorDescription = message }

    static func invalidPath(_ path: String) -> IntentFailure {
        IntentFailure(String(localized: "“\(path)” is not an absolute path. Enter a path that starts with /."))
    }

    static func invalidName(_ name: String) -> IntentFailure {
        IntentFailure(String(localized: "“\(name)” is not a valid name. Enter a name without slashes, and do not use “.” or “..”."))
    }

    static func invalidBundleIdentifier(_ bundleIdentifier: String) -> IntentFailure {
        IntentFailure(String(localized: "“\(bundleIdentifier)” is not a valid bundle identifier. Enter a different identifier."))
    }

    static func invalidSearch(_ query: String) -> IntentFailure {
        IntentFailure(String(localized: "“\(query)” is not a valid search. Enter the text to find."))
    }

    static let noDaemon = IntentFailure(String(localized: "Fila could not get root access. Install the Fila package on a device running custom firmware."))

    static func notAFile(_ path: String) -> IntentFailure {
        IntentFailure(String(localized: "“\(path)” is not a file. Choose a file."))
    }

    static func notADirectory(_ path: String) -> IntentFailure {
        IntentFailure(String(localized: "“\(path)” is not a folder. Choose a folder."))
    }

    static func notText(_ path: String) -> IntentFailure {
        IntentFailure(String(localized: "“\(path)” could not be read as text. Choose a text file."))
    }

    static func tooLarge(_ path: String) -> IntentFailure {
        IntentFailure(String(localized: "“\(path)” is too large to read as text. Choose a smaller file."))
    }

    static func tooManyEntries(_ path: String) -> IntentFailure {
        IntentFailure(String(localized: "“\(path)” holds too many items to list. Use the Find Files action instead."))
    }

    static let noWindow = IntentFailure(String(localized: "Fila did not open in time. Try again."))

    static func refused(_ failure: FilaFailure) -> IntentFailure {
        IntentFailure(FailureText.title(for: failure) + " · " + FailureText.summary(for: failure))
    }
}
