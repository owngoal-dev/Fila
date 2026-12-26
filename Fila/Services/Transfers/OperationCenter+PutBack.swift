import FilaClient
import FilaFileOps
import FilaProtocol
import Foundation

@MainActor
extension OperationCenter {
    func putBack(_ origins: [String], identity: UUID) async throws {
        var byVolume: [String: [String]] = [:]
        for origin in origins {
            let directory = (origin as NSString).deletingLastPathComponent
            let volume = try await session.perform(retryOnDisconnect: true) { try await $0.volumeInfo(for: directory) }
            byVolume[volume.mountPoint, default: []].append(origin)
        }
        for (mountPoint, group) in byVolume {
            let found = try await locate(group, identity: identity, inTrashOf: mountPoint)
            for origin in group {
                guard let source = found[origin] else { throw FilaFailure(code: .notFound, path: origin) }
                try await restore(source, to: origin, identity: identity)
            }
        }
    }

    private func locate(_ origins: [String], identity: UUID, inTrashOf mountPoint: String) async throws -> [String: String] {
        guard let backend = session.hello?.backend else { return [:] }
        let directory = LocalFileBackend.trashDirectory(backend: backend, volume: mountPoint)
        let wanted = Set(origins)
        let expectedID = Data(identity.uuidString.utf8)
        var found: [String: String] = [:]
        for try await page in DirectoryReader.pages(in: directory, session: session) {
            for node in page {
                let path = directory == "/" ? "/" + node.name : directory + "/" + node.name
                do {
                    let recorded = try await session.perform(retryOnDisconnect: true) { try await $0.extendedAttribute(FilaTrash.jobAttribute, at: path) }
                    guard recorded == expectedID else { continue }
                    let data = try await session.perform(retryOnDisconnect: true) { try await $0.extendedAttribute(FilaTrash.originAttribute, at: path) }
                    guard let origin = String(data: data, encoding: .utf8), wanted.contains(origin) else { continue }
                    guard found[origin] == nil else { throw FilaFailure(code: .invalidRequest, path: path) }
                    found[origin] = path
                } catch let failure as FilaFailure where failure.systemError == ENOATTR || failure.code == .notFound {
                    continue
                }
            }
        }
        return found
    }

    func putBack(trashed paths: [String]) async throws {
        var firstFailure: Error?
        for path in paths {
            do {
                let data = try await session.perform(retryOnDisconnect: true) { try await $0.extendedAttribute(FilaTrash.originAttribute, at: path) }
                guard let recorded = String(data: data, encoding: .utf8), recorded.hasPrefix("/") else {
                    throw FilaFailure(code: .operationFailed, systemError: ENOATTR, path: path)
                }
                let origin = try await followContainer(recorded, of: path)
                try await restore(path, to: origin)
            } catch let failure as FilaFailure where failure.code == .cancelled {
                throw firstFailure ?? failure
            } catch {
                firstFailure = firstFailure ?? error
            }
        }
        if let firstFailure { throw firstFailure }
    }

    private func followContainer(_ recorded: String, of path: String) async throws -> String {
        guard session.hello?.backend == .local(reach: .container) else { return recorded }
        let origin = try FilaTrash.origin(recorded, movedInto: FilaPath.resolve(NSHomeDirectory()))
        guard origin != recorded else { return recorded }
        // The restore job reads its target from the item itself.
        let change = AttributeChange(extendedAttribute: (FilaTrash.originAttribute, Data(origin.utf8)))
        _ = try await session.perform { try await $0.setAttributes(change, at: path) }
        return origin
    }

    private func restore(_ path: String, to original: String, identity: UUID? = nil) async throws {
        let outcome = try await awaitJob(
            JobRequest(kind: .restore, sources: [path], destination: (original as NSString).deletingLastPathComponent, trashID: identity),
            kind: .move,
            subtitle: Self.describe([path], destination: original),
            feedback: .silent
        )
        guard outcome.code == .success else { throw outcome }
    }
}
