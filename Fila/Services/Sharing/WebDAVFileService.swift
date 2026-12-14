import FilaClient
import FilaProtocol
import FilaRemote
import Foundation

final class WebDAVFileService: RemoteFileService {
    func list(_ directory: String) async throws -> [FileNode] {
        try await DirectoryReader.entries(in: directory, session: FileSession.shared)
    }

    func details(of path: String) async throws -> FileDetails {
        try await FileSession.shared.perform(retryOnDisconnect: true) { try await $0.details(of: path) }
    }

    func open(_ path: String, flags: Int32, mode: mode_t) async throws -> Int32 {
        try await FileSession.shared.perform { try await $0.open(path, flags: flags, mode: mode) }
    }

    func create(_ template: NodeTemplate, at path: String) async throws {
        try await FileSession.shared.perform { try await $0.create(template, at: path) }
    }

    func setAttributes(_ change: AttributeChange, at path: String) async throws {
        _ = try await FileSession.shared.perform { try await $0.setAttributes(change, at: path) }
    }

    func rename(_ source: String, to destination: String, exclusive: Bool) async throws {
        try await FileSession.shared.perform { try await $0.rename(source, to: destination, exclusive: exclusive) }
    }

    func replaceItem(at target: String, withTemporary temporary: String) async throws {
        try await FileSession.shared.perform { try await $0.replaceItem(at: target, withTemporary: temporary) }
    }

    func run(_ job: JobRequest) async throws {
        let kind: OperationCenter.Kind? = switch job.kind {
        case .copy: .copy
        case .move, .restore: .move
        case .delete: job.useTrash ? .trash : .delete
        case .search, .compress, .extract: nil
        }
        guard let kind else { throw FilaFailure(code: .invalidRequest) }
        let failure = try await FileSession.shared.operations.awaitJob(
            job,
            kind: kind,
            subtitle: OperationCenter.describe(job.sources, destination: job.destination),
            feedback: .silent,
        )
        guard failure.code == .success else { throw failure }
    }
}
