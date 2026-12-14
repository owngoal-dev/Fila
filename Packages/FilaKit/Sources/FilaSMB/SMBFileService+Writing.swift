import Darwin
import FilaBackendKit
import FilaLog
import Foundation
import SMBClient

extension SMBFileService: WritableFileService {
    public static let writeChunk: UInt32 = 1 << 20

    public func createDirectory(_ directory: ServicePath) async throws {
        let wire = try Self.wirePath(directory)
        do {
            try await connection.perform("mkdir", path: directory.description) { client in
                let response = try await client.session.create(
                    desiredAccess: [.readData, .readAttributes], fileAttributes: [], shareAccess: [.read, .write, .delete],
                    createDisposition: .create, createOptions: [.directoryFile], name: wire,
                )
                try await client.session.close(fileId: response.fileId)
            }
        } catch let error as SMBError {
            throw Self.classify(error, at: directory)
        }
    }

    public func writeFile(
        from descriptor: Int32, size: Int64, to destination: ServicePath, policy: PublishPolicy,
        progress: @escaping @Sendable (TransferProgress) -> Void,
    ) async throws {
        guard let parent = destination.parent else { throw WriteFailure.alreadyExists(destination) }
        let temporary = try parent.appending(".fila-transfer-" + UUID().uuidString)
        let temporaryWire = try Self.wirePath(temporary)
        let targetWire = try Self.wirePath(destination)
        let handle = try await connection.perform("create", path: temporary.description) { client in
            let response = try await client.session.create(
                desiredAccess: [.writeData, .appendData, .readAttributes, .writeAttributes, .synchronize],
                fileAttributes: [.normal], shareAccess: [], createDisposition: .create,
                createOptions: [.nonDirectoryFile], name: temporaryWire,
            )
            return SMBConnection.Handle(client: client, fileId: response.fileId, size: 0)
        }
        progress(TransferProgress(completed: 0, expected: size))
        var offset: UInt64 = 0
        do {
            let chunkLength = Int(min(Self.writeChunk, max(handle.client.session.maxWriteSize, 4096)))
            while true {
                try Task.checkCancellation()
                let chunk = try Self.read(descriptor, upTo: chunkLength)
                if chunk.isEmpty { break }
                var written = 0
                while written < chunk.count {
                    let piece = Data(chunk[(chunk.startIndex + written)...])
                    let start = offset
                    let count = try await connection.perform("write", on: handle, path: destination.description) { client in
                        Int(try await client.session.write(data: piece, fileId: handle.fileId, offset: start).count)
                    }
                    guard count > 0 else { throw SMBError.server(status: "WRITE accepted 0 bytes", path: destination.description) }
                    written += count
                    offset += UInt64(count)
                    progress(TransferProgress(completed: Int64(clamping: offset), expected: size))
                }
            }
            await connection.closeHandle(handle)
        } catch {
            await connection.closeHandle(handle)
            await discard(temporary)
            throw (error as? SMBError).map { Self.classify($0, at: destination) } ?? error
        }
        do {
            try Task.checkCancellation()
            let connection = connection, replace = policy == .replace
            try await Task.detached {
                try await connection.perform("publish", path: destination.description) { client in
                    do { try await client.session.rename(from: temporaryWire, to: targetWire, replaceIfExists: replace) }
                    catch { throw Self.unlessAnswered(error) }
                }
            }.value
        } catch let error as SMBError {
            switch error {
            case .timedOut, .disconnected:
                FilaLog.warning("smb: publication of \(destination) unanswered; outcome unknown")
                throw WriteFailure.publicationUnknown(destination)
            default:
                await discard(temporary)
                throw Self.classify(error, at: destination)
            }
        } catch {
            await discard(temporary)
            throw error
        }
    }

    public func removeFile(_ path: ServicePath) async throws {
        let wire = try Self.wirePath(path)
        do {
            try await connection.perform("unlink", path: path.description) { try await $0.session.deleteNode(path: wire, directory: false) }
        } catch let error as SMBError { throw Self.classify(error, at: path) }
    }

    public func removeEmptyDirectory(_ path: ServicePath) async throws {
        let wire = try Self.wirePath(path)
        do {
            try await connection.perform("rmdir", path: path.description) { try await $0.session.deleteNode(path: wire, directory: true) }
        } catch let error as SMBError { throw Self.classify(error, at: path) }
    }

    public func move(_ source: ServicePath, to destination: ServicePath, policy: PublishPolicy) async throws {
        let from = try Self.wirePath(source), to = try Self.wirePath(destination)
        do {
            try await connection.perform("rename", path: source.description) {
                try await $0.session.rename(from: from, to: to, replaceIfExists: policy == .replace)
            }
        } catch let error as SMBError {
            if case .notFound = error { throw WriteFailure.notFound(source) }
            throw Self.classify(error, at: destination)
        }
    }

    private func discard(_ temporary: ServicePath) async {
        guard let wire = try? Self.wirePath(temporary) else { return }
        let connection = connection
        let cleanup = Task.detached {
            try await connection.perform("discard", path: temporary.description) {
                try await $0.session.deleteNode(path: wire, directory: false)
            }
        }
        if await (try? cleanup.value) == nil { FilaLog.warning("smb: temporary \(temporary) could not be removed") }
    }

    private static func classify(_ error: SMBError, at path: ServicePath) -> Error {
        switch error {
        case .alreadyExists: WriteFailure.alreadyExists(path)
        case .notFound: WriteFailure.notFound(path)
        case .directoryNotEmpty: WriteFailure.notEmpty(path)
        default: error
        }
    }

    static func unlessAnswered(_ error: Error) -> Error { error is ErrorResponse ? error : SMBError.disconnected }

    private static func read(_ descriptor: Int32, upTo count: Int) throws -> Data {
        var buffer = Data(count: count)
        let got = try buffer.withUnsafeMutableBytes { raw -> Int in
            while true {
                let result = Darwin.read(descriptor, raw.baseAddress, count)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw SMBError.descriptorRead(code: errno)
                }
                return result
            }
        }
        buffer.count = got
        return buffer
    }
}
