import AlertController
import FilaClient
import FilaLog
import FilaProtocol
import Foundation
import UIKit

enum AtomicSave {
    static func write(_ data: Data, to path: String, link: any LocalFileAccess) async throws {
        let directory = (path as NSString).deletingLastPathComponent
        let temporary = (directory as NSString).appendingPathComponent(".fila-tmp-\(UUID().uuidString)")
        // O_CREAT | O_EXCL prevents symlink races on the staging path.
        let file = try await DescriptorFile.open(temporary, flags: O_CREAT | O_EXCL | O_WRONLY, mode: 0o600, link: link)
        do {
            try file.write(data)
            file.close()
        } catch {
            file.close()
            await FileSession.shared.discardTemporary(temporary)
            throw error
        }
        do {
            try await link.replaceItem(at: path, withTemporary: temporary)
        } catch {
            await FileSession.shared.discardTemporary(temporary)
            throw error
        }
        FilaLog.info("saved \(data.count) bytes to \(path)")
    }

    static func target(of path: String, link: any LocalFileAccess) async throws -> FileDetails {
        var details = try await link.details(of: path)
        var hops = 0
        while details.node.kind == .symbolicLink {
            guard hops < 32, let target = details.node.link?.target, !target.isEmpty else {
                throw FilaFailure(errno: ELOOP, path: path)
            }
            hops += 1
            let folder = (details.path as NSString).deletingLastPathComponent
            details = try await link.details(of: target.hasPrefix("/") ? target : (folder as NSString).appendingPathComponent(target))
        }
        return details
    }

    @MainActor
    static func save(
        _ data: Data,
        to path: String,
        expecting loaded: FileIdentity?,
        link: any LocalFileAccess,
        from presenter: UIViewController,
    ) async throws -> Outcome {
        let target = try await Self.target(of: path, link: link)
        if let loaded, FileIdentity(target.node) != loaded {
            let replace = await CardQuestion.ask(whenGone: false, from: presenter) { reply in
                AlertViewController(
                    title: String.LocalizationValue("File Changed on Disk"),
                    message: String.LocalizationValue("This file was changed after you opened it. Saving replaces those changes with yours."),
                ) { context in
                    context.addAction(title: String.LocalizationValue("Cancel")) { reply(context, false) }
                    context.addAction(title: String.LocalizationValue("Replace"), attribute: .accent) { reply(context, true) }
                }
            }
            guard replace else { return .kept }
        }
        try await write(data, to: target.path, link: link)
        let written = try? await link.details(of: target.path)
        return .saved(written.map { FileIdentity($0.node) })
    }

    enum Outcome {
        case saved(FileIdentity?)
        case kept
    }
}

struct FileIdentity: Equatable, Sendable {
    var inode: UInt64
    var size: Int64
    var modified: Double
}

extension FileIdentity {
    init(_ node: FileNode) {
        self.init(inode: node.inode, size: node.size, modified: node.modified)
    }
}
