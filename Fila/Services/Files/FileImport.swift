import FilaBackendUI
import FilaFileOps
import FilaLog
import FilaProtocol
import Foundation
import UniformTypeIdentifiers

enum FileImport {
    static func document(_ source: URL, into directory: URL) async throws -> URL {
        try await Task.detached {
            let accessed = source.startAccessingSecurityScopedResource()
            defer { if accessed { source.stopAccessingSecurityScopedResource() } }
            let coordinator = NSFileCoordinator()
            var coordinationError: NSError?
            var result: Result<URL, Error> = .failure(FilaFailure(errno: EIO, path: source.path))
            coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
                result = Result { try copy(url, named: source.lastPathComponent, into: directory) }
            }
            if let coordinationError { throw coordinationError }
            return try result.get()
        }.value
    }

    static func item(_ provider: NSItemProvider, conformingTo types: [UTType], into directory: URL) -> @Sendable () async throws -> URL {
        let (arrival, continuation) = AsyncThrowingStream.makeStream(of: URL.self)
        if let identifier = provider.fileTypeIdentifier(conformingTo: types) {
            let suggestedName = provider.suggestedName
            let load = provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                continuation.yield(with: Result {
                    if let error { throw error }
                    guard let url else { throw FilaFailure(errno: EIO) }
                    var name = suggestedName ?? url.lastPathComponent
                    if (name as NSString).pathExtension.isEmpty {
                        let suffix = url.pathExtension.isEmpty ? UTType(identifier)?.preferredFilenameExtension : url.pathExtension
                        if let suffix, !suffix.isEmpty { name += "." + suffix }
                    }
                    // Copy before returning: the provider removes its temporary URL on return.
                    return try copy(url, named: name, into: directory)
                })
                continuation.finish()
            }
            continuation.onTermination = { if case .cancelled = $0 { load.cancel() } }
        } else {
            continuation.finish(throwing: FilaFailure(errno: ENOTSUP))
        }
        return {
            for try await url in arrival { return url }
            throw CancellationError()
        }
    }

    private static func copy(_ source: URL, named name: String, into directory: URL) throws -> URL {
        guard FilaGuard.isComponent(name) else { throw FilaFailure(errno: EINVAL, path: name) }
        let target = directory.appendingPathComponent(name)
        try FileOperations(bootstrapRoot: "").copyRegularFile(at: source.path, to: target.path)
        FilaLog.info("imported \(name) into the workspace")
        return target
    }
}
