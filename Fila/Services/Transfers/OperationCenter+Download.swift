import FilaClient
import FilaProtocol
import FilaRemote
import Foundation

extension OperationCenter {
    @discardableResult
    func download(_ url: URL, into directory: String) -> UUID {
        let name = URLDownload.suggestedName(for: url)
        return run(kind: .download, title: Kind.download.runningTitle, subtitle: name + " → " + directory, affected: [directory]) { report in
            let staging = try await FileSession.shared.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: staging) }

            let file = try await URLDownload.fetch(url, into: staging) { progress in
                let update = JobProgress(
                    bytesDone: progress.received,
                    bytesTotal: max(0, progress.total),
                    itemsDone: 0,
                    itemsTotal: 0,
                    currentPath: progress.name,
                )
                Task { @MainActor in report(update) }
            }
            try await Self.place(file, into: directory)
        }
    }

    private static func place(_ file: URL, into directory: String) async throws {
        let session = FileSession.shared
        let temporary = (directory as NSString).appendingPathComponent(".fila-tmp-\(UUID().uuidString)")
        let descriptor = try await session.perform { try await $0.open(temporary, flags: O_CREAT | O_EXCL | O_WRONLY, mode: 0o600) }
        do {
            try await DescriptorIO.blocking { try DescriptorIO.copyAndClose(descriptor, from: file, isCancelled: $0) }
            _ = try await session.perform { try await $0.setAttributes(.newItemDefaults, at: temporary) }
            try await claim(temporary, named: file.lastPathComponent, in: directory)
        } catch {
            await session.discardTemporary(temporary)
            throw error
        }
    }

    private static func claim(_ temporary: String, named name: String, in directory: String) async throws {
        let stem = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension
        for attempt in 1 ... 64 {
            var candidate = attempt == 1 ? stem : "\(stem) \(attempt)"
            if !suffix.isEmpty { candidate += "." + suffix }
            do {
                let target = (directory as NSString).appendingPathComponent(candidate)
                try await FileSession.shared.perform { try await $0.rename(temporary, to: target, exclusive: true) }
                return
            } catch let failure as FilaFailure where failure.systemError == EEXIST {
                continue
            }
        }
        throw FilaFailure(code: .operationFailed, systemError: EEXIST, path: directory)
    }
}
