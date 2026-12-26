import Darwin
import FilaProtocol
import Foundation

public struct FileOperations: Sendable {
    public let bootstrapRoot: String
    let writableRoot: String?
    /// Holds the trash of every volume when set, for a process that cannot write to a volume's mount point.
    let trashBase: String?
    public let archiveHelper: String?

    public init(bootstrapRoot: String, writableRoot: String? = nil, trashBase: String? = nil, archiveHelper: String? = nil) {
        self.bootstrapRoot = bootstrapRoot
        self.writableRoot = writableRoot
        self.trashBase = trashBase
        self.archiveHelper = archiveHelper
    }

    func trashBase(volumeMountPoint: String) throws -> String {
        if let base = trashBase ?? writableRoot { return try FilaPath.resolve(base) }
        return bootstrapRoot.isEmpty ? volumeMountPoint : try FilaPath.resolve(bootstrapRoot)
    }

    func resolveForWrite(_ path: String, changesInode: Bool = false) throws -> String {
        let resolved = try FilaPath.canonical(path)
        if let writableRoot {
            let root = try FilaPath.resolve(writableRoot)
            guard resolved == root || FilaGuard.isAncestor(root, of: resolved) else {
                throw FilaFailure(errno: EROFS, path: resolved)
            }
            if changesInode {
                var metadata = stat()
                if lstat(resolved, &metadata) == 0 {
                    try requireUnshared(metadata, path: resolved)
                } else if Darwin.errno != ENOENT {
                    throw FilaFailure(errno: Darwin.errno, path: resolved)
                }
            }
        }
        return resolved
    }

    /// Under a writable root, refuse in-place changes to shared inodes whose other link may lie outside.
    func requireUnshared(_ metadata: stat, path: String) throws {
        guard writableRoot == nil || metadata.st_mode & S_IFMT == S_IFDIR || metadata.st_nlink <= 1 else {
            throw FilaFailure(errno: EROFS, path: path)
        }
    }

    public func resolveForDestruction(_ path: String, overrideGuard: Bool = false) throws -> String {
        let resolved = try resolveForWrite(path)
        if let writableRoot {
            guard try resolved != FilaPath.resolve(writableRoot) else {
                throw FilaFailure(code: .protectedPath, path: resolved)
            }
            return resolved
        }
        for spelling in guardedSpellings(of: path, canonical: resolved) {
            guard FilaGuard.isDestructionProtected(spelling, bootstrapRoot: bootstrapRoot) else { continue }
            guard overrideGuard, !isIrrecoverable(spelling) else {
                throw FilaFailure(code: .protectedPath, path: resolved)
            }
        }
        return resolved
    }

    /// Check both the link spelling and its resolved target so unlinking `/var` hits `/private/var`'s guard.
    private func guardedSpellings(of path: String, canonical: String) -> [String] {
        guard let target = try? FilaPath.resolve(path), target != canonical else { return [canonical] }
        return [canonical, target]
    }

    public func isDestructionProtected(_ canonicalPath: String) -> Bool {
        if writableRoot != nil { return (try? resolveForDestruction(canonicalPath)) == nil }
        return FilaGuard.isDestructionProtected(canonicalPath, bootstrapRoot: bootstrapRoot)
    }

    private func isIrrecoverable(_ canonicalPath: String) -> Bool {
        let target = FilaGuard.normalize(canonicalPath)
        if target == "/" { return true }
        let bootstrap = FilaGuard.normalize(bootstrapRoot)
        guard bootstrap != "/" else { return false }
        return target == bootstrap || FilaGuard.isAncestor(target, of: bootstrap)
    }
}
