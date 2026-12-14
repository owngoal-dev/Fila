import FilaBackendKit
@testable import FilaSMB
import Foundation
import Testing

// Live SMB2 integration suite; runs when FILA_SMB_SERVER and FILA_SMB_FIXTURES are set.
@Suite("SMB live server", .serialized)
struct SMBLiveServerTests {
    struct Server {
        let host: String, port: Int, share: String, user: String?, password: String?, fixtures: URL

        static var configured: Server? {
            let env = ProcessInfo.processInfo.environment
            guard let server = env["FILA_SMB_SERVER"], let fixtures = env["FILA_SMB_FIXTURES"] else { return nil }
            let pieces = server.split(separator: ":")
            let port = pieces.count > 1 ? Int(pieces[1]) ?? SMBProfile.defaultPort : SMBProfile.defaultPort
            return Server(
                host: String(pieces[0]), port: port, share: env["FILA_SMB_SHARE"] ?? "SHARE",
                user: env["FILA_SMB_USER"], password: env["FILA_SMB_PASSWORD"], fixtures: URL(fileURLWithPath: fixtures),
            )
        }

        func profile(share: String? = nil, user: String?? = nil) -> SMBProfile {
            SMBProfile(name: "Live", host: host, port: port, share: share ?? self.share, username: user ?? self.user)
        }

        func service(password: String?? = nil, requestTimeout: TimeInterval = 30) -> SMBFileService {
            SMBFileService(profile: profile(), password: password ?? self.password, pollInterval: 0.2, connectTimeout: 10, requestTimeout: requestTimeout)
        }

        func withFixture(prefix: String = "live", _ body: (String, URL) async throws -> Void) async throws {
            let name = "\(prefix)-" + UUID().uuidString.prefix(8)
            let directory = fixtures.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            try await body(name, directory)
        }
    }

    private func stagingDescriptor() throws -> (Int32, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("smb-staging-" + UUID().uuidString)
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        try #require(descriptor >= 0)
        return (descriptor, url)
    }

    @Test
    func `Listing pulls a large directory page by page and keeps every name`() async throws {
        guard let server = Server.configured else { return }
        try await server.withFixture { name, directory in
            for index in 0 ..< 2500 { FileManager.default.createFile(atPath: directory.appendingPathComponent("entry-\(index).txt").path, contents: nil) }
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("日本語 папка"), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: directory.appendingPathComponent("émoji 🎉.bin").path, contents: Data([1, 2, 3]))
            let service = server.service()
            var batches = 0, names: Set<String> = [], directories: [String] = []
            for try await batch in try await service.list(ServicePath(name)) {
                batches += 1
                #expect(!batch.isEmpty)
                for entry in batch {
                    names.insert(entry.name)
                    if entry.kind == .directory { directories.append(entry.name) }
                    if entry.name == "émoji 🎉.bin" { #expect(entry.size == 3) }
                }
            }
            #expect(batches > 1 && names.count == 2502 && !names.contains(".") && names.contains("日本語 папка") && directories == ["日本語 папка"])
            await service.disconnect()
        }
    }

    @Test
    func `Stopping a listing early closes its handle and the next listing still works`() async throws {
        guard let server = Server.configured else { return }
        try await server.withFixture { name, directory in
            for index in 0 ..< 1200 { FileManager.default.createFile(atPath: directory.appendingPathComponent("e\(index)").path, contents: nil) }
            let service = server.service(), path = try ServicePath(name)
            let iterator = try await service.list(path).makeAsyncIterator()
            #expect(try await iterator.next()?.isEmpty == false)
            let task = Task {
                var count = 0
                for try await batch in try await service.list(path) { count += batch.count }
                return count
            }
            #expect(try await task.value == 1200)
            await service.disconnect()
        }
    }

    @Test
    func `Details describe the root, a file, an empty file and a missing path honestly`() async throws {
        guard let server = Server.configured else { return }
        try await server.withFixture { name, directory in
            FileManager.default.createFile(atPath: directory.appendingPathComponent("five").path, contents: Data("hello".utf8))
            FileManager.default.createFile(atPath: directory.appendingPathComponent("empty").path, contents: Data())
            let service = server.service()
            let root = try await service.details(.root)
            #expect(root.kind == .directory && root.name == server.share)
            let five = try await service.details(ServicePath("\(name)/five"))
            #expect(five.kind == .file && five.size == 5 && five.modified != nil)
            #expect(try await service.details(ServicePath("\(name)/empty")).size == 0)
            await #expect(throws: SMBError.notFound(path: "\(name)/missing")) { _ = try await service.details(ServicePath("\(name)/missing")) }
            await service.disconnect()
        }
    }

    @Test
    func `A large file is copied in bounded chunks with monotonic progress; an empty one reports zero`() async throws {
        guard let server = Server.configured else { return }
        try await server.withFixture { name, directory in
            let size = 48 * 1024 * 1024
            var content = Data(count: size)
            content.withUnsafeMutableBytes { buffer in
                for index in stride(from: 0, to: size, by: 4096) { buffer[index] = UInt8(truncatingIfNeeded: index / 4096) }
            }
            try content.write(to: directory.appendingPathComponent("big"))
            FileManager.default.createFile(atPath: directory.appendingPathComponent("empty").path, contents: Data())
            let service = server.service()
            let (descriptor, staging) = try stagingDescriptor()
            defer { close(descriptor); try? FileManager.default.removeItem(at: staging) }
            let progress = LockedLog<TransferProgress>()
            try await service.copyContents(of: ServicePath("\(name)/big"), to: descriptor) { progress.append($0) }
            let reports = progress.items
            #expect(reports.first?.completed == 0 && reports.last?.completed == Int64(size) && reports.allSatisfy { $0.expected == Int64(size) })
            #expect(zip(reports, reports.dropFirst()).allSatisfy { $0.completed <= $1.completed } && reports.count > 10)
            #expect(try Data(contentsOf: staging) == content)

            let (emptyDescriptor, emptyStaging) = try stagingDescriptor()
            defer { close(emptyDescriptor); try? FileManager.default.removeItem(at: emptyStaging) }
            let emptyProgress = LockedLog<TransferProgress>()
            try await service.copyContents(of: ServicePath("\(name)/empty"), to: emptyDescriptor) { emptyProgress.append($0) }
            #expect(emptyProgress.items.map(\.completed) == [0] && emptyProgress.items.first?.expected == 0)
            await service.disconnect()
        }
    }

    @Test
    func `Cancelling a transfer stops it, leaves the descriptor alone afterwards, and the next request reconnects`() async throws {
        guard let server = Server.configured else { return }
        try await server.withFixture { name, directory in
            try Data(count: 64 * 1024 * 1024).write(to: directory.appendingPathComponent("big"))
            let service = server.service()
            let (descriptor, staging) = try stagingDescriptor()
            defer { close(descriptor); try? FileManager.default.removeItem(at: staging) }
            let progress = LockedLog<TransferProgress>()
            let transfer = Task { try await service.copyContents(of: ServicePath("\(name)/big"), to: descriptor) { progress.append($0) } }
            while progress.items.count < 3 { try await Task.sleep(nanoseconds: 10_000_000) }
            transfer.cancel()
            switch await transfer.result {
            case .success: Issue.record("a cancelled transfer completed")
            case let .failure(error): #expect(error is CancellationError || (error as? SMBError) == .disconnected, "got \(error)")
            }
            let sizeAtReturn = try FileManager.default.attributesOfItem(atPath: staging.path)[.size] as? Int
            try await Task.sleep(nanoseconds: 200_000_000)
            let sizeLater = try FileManager.default.attributesOfItem(atPath: staging.path)[.size] as? Int
            #expect(sizeAtReturn == sizeLater && (sizeLater ?? 0) < 64 * 1024 * 1024)
            #expect(try await service.details(ServicePath("\(name)/big")).size == Int64(64 * 1024 * 1024))
            await service.disconnect()
        }
    }

    @Test
    func `A connection past its budget fails as a timeout, within that budget`() async throws {
        guard Server.configured != nil else { return }
        let service = SMBFileService(profile: SMBProfile(name: "Nowhere", host: "192.0.2.1", share: "s"), password: nil, connectTimeout: 1, requestTimeout: 1)
        let started = Date()
        await #expect(throws: SMBError.timedOut(operation: "connect")) { _ = try await service.details(.root) }
        #expect(Date().timeIntervalSince(started) < 4)
        await service.disconnect()
    }

    @Test
    func `A request past its budget retires the session and the next request reconnects`() async throws {
        guard let server = Server.configured else { return }
        try await server.withFixture { name, directory in
            try Data(count: 32 * 1024 * 1024).write(to: directory.appendingPathComponent("big"))
            let service = server.service()
            _ = try await service.details(ServicePath("\(name)/big"))
            await service.connection.setRequestTimeout(0)
            let (descriptor, staging) = try stagingDescriptor()
            defer { close(descriptor); try? FileManager.default.removeItem(at: staging) }
            var sawTimeout = false
            do { try await service.copyContents(of: ServicePath("\(name)/big"), to: descriptor) { _ in } }
            catch let error as SMBError {
                if case .timedOut = error { sawTimeout = true }
                if error == .disconnected { sawTimeout = true }
            }
            #expect(sawTimeout)
            await service.connection.setRequestTimeout(30)
            #expect(try await service.details(ServicePath("\(name)/big")).size == Int64(32 * 1024 * 1024))
            await service.disconnect()
        }
    }

    @Test
    func `Wrong password and unknown share are named, and the connection fails within its budget`() async throws {
        guard let server = Server.configured, server.user != nil else { return }
        await #expect(throws: SMBError.authenticationFailed) { _ = try await server.service(password: .some("not-the-password")).details(.root) }
        let unknownShare = SMBFileService(profile: server.profile(share: "no-such-share"), password: server.password, connectTimeout: 10)
        await #expect(throws: SMBError.shareNotFound("no-such-share")) { _ = try await unknownShare.details(.root) }
    }

    @Test
    func `A change stream hints at once, then when the directory changes, and ends when the session is lost`() async throws {
        guard let server = Server.configured else { return }
        try await server.withFixture { name, directory in
            let service = server.service(), path = try ServicePath(name), hints = HintLog()
            let consumer = Task {
                do { for try await _ in try await service.changes(in: path) { hints.hinted() }; return nil as SMBError? }
                catch { return error as? SMBError }
            }
            try await hints.wait(for: 1, seconds: 5)
            await #expect(service.observation.subscriberCount == 1)
            let otherHints = HintLog()
            let other = Task { for try await _ in try await service.changes(in: .root) { otherHints.hinted() } }
            try await otherHints.wait(for: 1, seconds: 5)
            try await Task.sleep(nanoseconds: 300_000_000)
            FileManager.default.createFile(atPath: directory.appendingPathComponent("new").path, contents: Data("x".utf8))
            try await hints.wait(for: 2, seconds: 5)
            #expect(otherHints.count == 1)
            await service.disconnect()
            #expect(await consumer.value == .disconnected)
            other.cancel()
        }
    }
}

final class HintLog: @unchecked Sendable {
    private let lock = NSLock()
    private var hints = 0
    func hinted() { lock.withLock { hints += 1 } }
    var count: Int { lock.withLock { hints } }
    struct Timeout: Error {}

    func wait(for expected: Int, seconds: Double) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while count < expected {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
