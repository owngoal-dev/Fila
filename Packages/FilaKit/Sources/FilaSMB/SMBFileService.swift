import Darwin
import FilaBackendKit
import FilaLog
import Foundation
import SMBClient

public final class SMBFileService: FileService, @unchecked Sendable {
    public static let readChunk: UInt32 = 1 << 20
    private static let reserved: Set<Character> = ["\\", ":", "*", "?", "\"", "<", ">", "|"]
    private static let fileTimeEpochOffset: Double = 11_644_473_600

    let connection: SMBConnection
    public let observation: RemoteDirectoryObservation
    private let lostHandlerToken = UUID()

    init(connection: SMBConnection, observation: RemoteDirectoryObservation) {
        self.connection = connection
        self.observation = observation
    }

    public convenience init(
        profile: SMBProfile,
        password: String?,
        pollInterval: TimeInterval = RemoteDirectoryObservation.pollInterval,
        connectTimeout: TimeInterval = 20,
        requestTimeout: TimeInterval = 30,
    ) {
        let configuration = SMBConnection.Configuration(
            host: profile.host, port: profile.port, share: profile.share,
            domain: profile.domain, username: profile.username, password: password,
        )
        self.init(
            connection: SMBConnection(configuration: configuration, connectTimeout: connectTimeout, requestTimeout: requestTimeout),
            observation: RemoteDirectoryObservation(interval: pollInterval),
        )
    }

    func installObservation() async {
        let observation = observation
        await connection.installLostHandler(lostHandlerToken) { reason in
            Task { @MainActor in observation.finishAll(throwing: reason) }
        }
    }

    public func disconnect() async {
        await connection.close()
        await MainActor.run { observation.finishAll(throwing: SMBError.disconnected) }
    }

    @MainActor
    public func invalidate(_ directories: [ServicePath]) { observation.invalidate(directories.map(\.description)) }

    public func list(_ directory: ServicePath) async throws -> FileListing {
        let wire = try Self.wirePath(directory)
        await installObservation()
        let connection = connection
        return FileListing {
            let cursor = ListingCursor(connection: connection, wire: wire)
            return FileListing.Source(next: { try await cursor.next() }, close: { await cursor.close() })
        }
    }

    public func details(_ path: ServicePath) async throws -> FileEntry {
        let wire = try Self.wirePath(path)
        let (stat, tag) = try await connection.perform("details", path: path.description) { client -> (Create.Response, UInt32?) in
            let stat = try await client.session.nodeStat(path: wire)
            guard stat.fileAttributes.contains(.reparsePoint) else { return (stat, nil) }
            do { return try await (stat, client.session.reparseTag(path: wire)) }
            catch is ErrorResponse { return (stat, nil) }
        }
        let attributes = stat.fileAttributes
        return FileEntry(
            name: path.name ?? connection.configuration.share,
            kind: SMBEntry.kind(attributes, reparseTag: tag),
            size: attributes.contains(.directory) ? nil : Int64(clamping: stat.endOfFile),
            modified: Self.date(fileTime: stat.lastWriteTime),
            isHidden: attributes.contains(.hidden) || (path.name?.hasPrefix(".") ?? false),
        )
    }

    public func copyContents(of path: ServicePath, to descriptor: Int32, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        let wire = try Self.wirePath(path)
        let handle = try await connection.perform("open", path: path.description) { client in
            let response = try await client.session.create(
                desiredAccess: [.genericRead], fileAttributes: [], shareAccess: [.read],
                createDisposition: .open, createOptions: [], name: wire,
            )
            return SMBConnection.Handle(client: client, fileId: response.fileId, size: response.endOfFile)
        }
        let expected = Int64(clamping: handle.size)
        var offset: UInt64 = 0
        progress(TransferProgress(completed: 0, expected: expected))
        do {
            while offset < handle.size {
                try Task.checkCancellation()
                let chunkLength = min(Self.readChunk, UInt32(clamping: handle.size - offset))
                let start = offset
                let chunk = try await connection.perform("read", on: handle, path: path.description) { client in
                    let response = try await client.session.read(fileId: handle.fileId, offset: start, length: chunkLength)
                    return ReadChunk(data: response.buffer, endOfFile: NTStatus(response.header.status) == .endOfFile)
                }
                if chunk.data.isEmpty { break }
                try Self.write(chunk.data, to: descriptor)
                offset += UInt64(chunk.data.count)
                progress(TransferProgress(completed: Int64(clamping: offset), expected: expected))
                if chunk.endOfFile { break }
            }
        } catch {
            await connection.closeHandle(handle)
            throw error
        }
        await connection.closeHandle(handle)
    }

    public func changes(in directory: ServicePath) async throws -> AsyncThrowingStream<Void, Error> {
        let wire = try Self.wirePath(directory)
        await installObservation()
        let connection = connection
        return await observation.subscribe(directory.description) {
            let stat = try await connection.perform("details", path: directory.description) { try await $0.fileStat(path: wire) }
            return "\(Self.date(stat.lastWriteTime)?.timeIntervalSince1970 ?? 0)"
        }
    }

    private struct ReadChunk: Sendable {
        let data: Data
        let endOfFile: Bool
    }

    static func wirePath(_ path: ServicePath) throws -> String {
        for component in path.components where component.contains(where: { Self.reserved.contains($0) }) {
            throw SMBError.invalidName(component)
        }
        return path.components.joined(separator: "\\")
    }

    static func date(_ date: Date) -> Date? {
        date.timeIntervalSince1970 <= -fileTimeEpochOffset + 1 ? nil : date
    }

    static func date(fileTime raw: UInt64) -> Date? {
        raw == 0 ? nil : Date(timeIntervalSince1970: Double(raw) / 10_000_000 - fileTimeEpochOffset)
    }

    static func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let result = Darwin.write(descriptor, buffer.baseAddress! + written, buffer.count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw SMBError.descriptorWrite(code: errno)
                }
                written += result
            }
        }
    }
}

public enum SMBShares {
    public static func list(profile: SMBProfile, password: String?, timeout: TimeInterval = 20) async throws -> [String] {
        try await SMBConnection.listShares(SMBConnection.Configuration(
            host: profile.host, port: profile.port, share: profile.share,
            domain: profile.domain, username: profile.username, password: password,
        ), timeout: timeout)
    }
}

actor ListingCursor {
    private let connection: SMBConnection
    private let wire: String
    private var handle: SMBConnection.Handle?
    private var restart = true
    private var finished = false

    init(connection: SMBConnection, wire: String) {
        self.connection = connection
        self.wire = wire
    }

    func next() async throws -> [FileEntry]? {
        guard !finished else { return nil }
        let handle = try await open()
        let wire = wire, restart = restart
        let page = try await connection.perform("list", on: handle, path: wire) { client in
            let page = try await client.session.queryDirectoryPage(fileId: handle.fileId, restart: restart)
            return ListingPage(files: page.files.map(SMBEntry.init), hasMore: page.hasMore)
        }
        self.restart = false
        let entries = page.files.filter { $0.name != "." && $0.name != ".." }.map(\.entry)
        if !page.hasMore {
            finished = true
            await close()
            if entries.isEmpty { return nil }
        }
        return entries
    }

    func close() async {
        finished = true
        guard let handle else { return }
        self.handle = nil
        await connection.closeHandle(handle)
    }

    private func open() async throws -> SMBConnection.Handle {
        if let handle { return handle }
        let wire = wire
        let handle = try await connection.perform("open", path: wire) { client in
            let response = try await client.session.create(
                desiredAccess: [.readData, .readAttributes, .synchronize], fileAttributes: [.directory],
                shareAccess: [.read, .write, .delete], createDisposition: .open, createOptions: [.directoryFile], name: wire,
            )
            return SMBConnection.Handle(client: client, fileId: response.fileId, size: 0)
        }
        self.handle = handle
        return handle
    }
}

private struct ListingPage: Sendable {
    let files: [SMBEntry]
    let hasMore: Bool
}

struct SMBEntry: Sendable {
    let name: String
    let entry: FileEntry

    init(_ information: FileDirectoryInformation) {
        name = information.fileName
        let attributes = information.fileAttributes
        entry = FileEntry(
            name: name,
            kind: Self.kind(attributes),
            size: attributes.contains(.directory) ? nil : Int64(clamping: information.endOfFile),
            modified: SMBFileService.date(fileTime: information.lastWriteTime),
            isHidden: attributes.contains(.hidden) || name.hasPrefix("."),
        )
    }

    static func kind(_ attributes: FileAttributes, reparseTag: UInt32? = nil) -> FileEntry.Kind {
        if attributes.contains(.reparsePoint), reparseTag.map({ $0 & 0x2000_0000 != 0 }) ?? true {
            .symbolicLink(resolved: attributes.contains(.directory) ? .directory : .file)
        } else if attributes.contains(.directory) {
            .directory
        } else {
            .file
        }
    }
}
