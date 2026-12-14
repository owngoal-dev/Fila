import Darwin
import FilaProtocol
import Foundation

public extension FileOperations {
    func removeEmptyDirectory(at path: String) throws {
        let resolved = try resolveForDestruction(path)
        let (directory, name) = filaSplit(resolved)
        try filaWithDirectory(directory) { parent in
            try filaCheck(resolved) { unlinkat(parent, name, AT_REMOVEDIR) }
        }
    }

    func removeNode(at path: String, directory: Bool, overrideGuard: Bool = false) throws {
        let resolved = try resolveForDestruction(path, overrideGuard: overrideGuard)
        let (parentPath, name) = filaSplit(resolved)
        try filaWithDirectory(parentPath) { parent in
            var metadata = stat()
            try filaCheck(resolved) { fstatat(parent, name, &metadata, AT_SYMLINK_NOFOLLOW) }
            let isDirectory = metadata.st_mode & S_IFMT == S_IFDIR
            guard isDirectory == directory else {
                throw FilaFailure(errno: isDirectory ? EISDIR : ENOTDIR, path: resolved)
            }
            try filaCheck(resolved) { unlinkat(parent, name, directory ? AT_REMOVEDIR : 0) }
        }
    }

    func create(_ template: NodeTemplate, at path: String, mode: mode_t? = nil) throws {
        let resolved = try resolveForWrite(path)
        switch template {
        case .directory:
            try filaCheck(resolved) { mkdir(resolved, mode ?? 0o700) }
        case .emptyFile:
            let descriptor = try filaCheck(resolved) { Darwin.open(resolved, O_CREAT | O_EXCL | O_WRONLY, mode ?? 0o600) }
            close(descriptor)
        case let .symbolicLink(target):
            try filaCheck(resolved) { symlink(target, resolved) }
        case let .hardLink(existing):
            let target = try resolveForWrite(existing)
            try filaCheck(resolved) { linkat(AT_FDCWD, target, AT_FDCWD, resolved, 0) }
            return
        }
        guard mode == nil else { return }
        do {
            try setAttributes(.newItemDefaults, at: resolved)
        } catch {
            _ = template == .directory ? rmdir(resolved) : unlink(resolved)
            throw error
        }
    }

    func rename(
        _ source: String,
        to destination: String,
        exclusive: Bool = false,
        overrideGuard: Bool = false,
    ) throws {
        let from = try resolveForDestruction(source, overrideGuard: overrideGuard)
        let to = try resolveForWrite(destination)
        if !exclusive, filaExists(to) {
            _ = try resolveForDestruction(to, overrideGuard: overrideGuard)
            if try filaRemoveSecondName(from, of: to) { return }
        }
        let failure = try filaRename(from, to: to, flags: exclusive ? UInt32(RENAME_EXCL) : 0)
        guard failure == 0 else { throw FilaFailure(errno: failure, path: from) }
    }
}

/// Handles replacing rename between two distinct hard links to the same inode (where POSIX `rename(2)` is a no-op).
private func filaRemoveSecondName(_ source: String, of target: String) throws -> Bool {
    let (sourceDirectory, sourceName) = filaSplit(source)
    let (targetDirectory, targetName) = filaSplit(target)
    return try filaWithDirectory(sourceDirectory) { from in
        try filaWithDirectory(targetDirectory) { into in
            var found = stat()
            var named = stat()
            guard fstatat(from, sourceName, &found, AT_SYMLINK_NOFOLLOW) == 0,
                  fstatat(into, targetName, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  found.st_dev == named.st_dev, found.st_ino == named.st_ino,
                  found.st_mode & S_IFMT != S_IFDIR, found.st_nlink > 1
            else { return false }
            var fromFolder = stat()
            var intoFolder = stat()
            guard fstat(from, &fromFolder) == 0, fstat(into, &intoFolder) == 0 else { return false }
            // Keep case-only renames on case-insensitive volumes as real kernel renames.
            if fromFolder.st_dev == intoFolder.st_dev, fromFolder.st_ino == intoFolder.st_ino {
                guard let stored = filaStoredName(sourceName, in: from),
                      let other = filaStoredName(targetName, in: into),
                      stored != other
                else { return false }
            }
            try filaCheck(source) { unlinkat(from, sourceName, 0) }
            return true
        }
    }
}

private func filaStoredName(_ name: String, in directory: Int32) -> [UInt8]? {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.commonattr = attrgroup_t(ATTR_CMN_NAME)
    let header = MemoryLayout<UInt32>.size + MemoryLayout<attrreference_t>.size
    var buffer = [UInt8](repeating: 0, count: header + Int(MAXPATHLEN))
    return buffer.withUnsafeMutableBytes { raw -> [UInt8]? in
        guard let base = raw.baseAddress,
              getattrlistat(directory, name, &request, base, raw.count, UInt(FSOPT_NOFOLLOW)) == 0
        else { return nil }
        let reference = base + MemoryLayout<UInt32>.size
        let offset = Int(reference.loadUnaligned(fromByteOffset: 0, as: Int32.self))
        let length = Int(reference.loadUnaligned(fromByteOffset: MemoryLayout<Int32>.size, as: UInt32.self))
        let start = MemoryLayout<UInt32>.size + offset
        guard length > 1, start >= header, start + length <= raw.count else { return nil }
        return Array(raw[start ..< start + length - 1])
    }
}
