// Kept in step with FilaRemoteTests/LocalService.swift (independent test targets).
import CRemoveFile
import Darwin
import FilaFileOps
import FilaProtocol
import FilaRemote
import Foundation

final class LocalService: RemoteFileService, @unchecked Sendable {
    let operations: FileOperations
    private let jobDelayNanoseconds: UInt64

    init(bootstrapRoot: String = "", jobDelayNanoseconds: UInt64 = 0) {
        operations = FileOperations(bootstrapRoot: bootstrapRoot)
        self.jobDelayNanoseconds = jobDelayNanoseconds
    }

    func list(_ directory: String) async throws -> [FileNode] {
        let listings = ListingRegistry()
        defer { listings.closeAll() }
        var entries: [FileNode] = [], cursor: UInt64 = 0
        repeat {
            let page = try listings.page(directory: directory, cursor: cursor)
            entries.append(contentsOf: page.entries)
            cursor = page.cursor
        } while cursor != 0
        return entries
    }

    func details(of path: String) async throws -> FileDetails { try operations.details(of: path) }
    func open(_ path: String, flags: Int32, mode: mode_t) async throws -> Int32 { try operations.open(path, flags: flags, mode: mode) }
    func create(_ template: NodeTemplate, at path: String) async throws { try operations.create(template, at: path) }
    func setAttributes(_ change: AttributeChange, at path: String) async throws { try operations.setAttributes(change, at: path) }
    func rename(_ source: String, to destination: String, exclusive: Bool) async throws { try operations.rename(source, to: destination, exclusive: exclusive) }
    func replaceItem(at target: String, withTemporary temporary: String) async throws { try operations.replaceItem(at: target, withTemporary: temporary) }

    func run(_ job: JobRequest) async throws {
        if jobDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: jobDelayNanoseconds) }
        let operations = operations
        let failure = await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: FileJob(request: job, operations: operations).run(report: { _ in })) }.start()
        }
        guard failure.code == .success else { throw failure }
    }
}

final class Scratch {
    let root: String

    init() {
        let created = "/private/tmp/fila-remote-tests-\(getpid())-\(UInt32.random(in: 0 ..< .max))"
        precondition(mkdir(created, 0o755) == 0, "scratch: \(String(cString: strerror(errno)))")
        root = created
    }

    deinit { removefile(root, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) }

    func path(_ relative: String) -> String { relative.isEmpty ? root : root + "/" + relative }

    @discardableResult
    func directory(_ relative: String) -> String {
        let path = path(relative)
        precondition(mkdir(path, 0o755) == 0 || errno == EEXIST, "mkdir \(path)")
        return path
    }

    @discardableResult
    func file(_ relative: String, contents: String = "fila") -> String {
        let path = path(relative)
        let descriptor = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0o644)
        precondition(descriptor >= 0, "open \(path)")
        contents.withCString { _ = write(descriptor, $0, strlen($0)) }
        close(descriptor)
        return path
    }

    func contents(_ relative: String) -> String? {
        FileManager.default.contents(atPath: path(relative)).flatMap { String(data: $0, encoding: .utf8) }
    }

    func exists(_ relative: String) -> Bool {
        var found = stat()
        return lstat(path(relative), &found) == 0
    }
}
