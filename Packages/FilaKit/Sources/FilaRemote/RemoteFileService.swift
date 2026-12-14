import FilaProtocol
import Foundation

public protocol RemoteFileService: Sendable {
    func list(_ directory: String) async throws -> [FileNode]
    func details(of path: String) async throws -> FileDetails
    func open(_ path: String, flags: Int32, mode: mode_t) async throws -> Int32
    func create(_ template: NodeTemplate, at path: String) async throws
    func setAttributes(_ change: AttributeChange, at path: String) async throws
    func rename(_ source: String, to destination: String, exclusive: Bool) async throws
    func replaceItem(at target: String, withTemporary temporary: String) async throws
    func run(_ job: JobRequest) async throws
}

public extension RemoteFileService {
    func resolvedPath(of path: String) async -> String? {
        var current = path
        var remainder: [String] = []
        var hops = 0
        while true {
            let found: FileDetails?
            do {
                found = try await details(of: current)
            } catch let failure as FilaFailure where failure.systemError == ENOENT || failure.systemError == ENOTDIR {
                found = nil
            } catch {
                return nil
            }
            guard let details = found else {
                guard current != "/", current.hasPrefix("/") else { return nil }
                let name = RemotePath.name(of: current)
                guard name != ".", name != ".." else { return nil }
                remainder.insert(name, at: 0)
                current = RemotePath.parent(of: current)
                continue
            }
            guard details.node.kind == .symbolicLink else {
                return remainder.reduce(details.path) { RemotePath.join($0, $1) }
            }
            hops += 1
            guard hops <= Int(MAXSYMLINKS), let target = details.node.link?.target, !target.isEmpty else { return nil }
            current = target.hasPrefix("/") ? target : RemotePath.join(RemotePath.parent(of: details.path), target)
        }
    }
}
