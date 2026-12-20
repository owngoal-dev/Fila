import Darwin
import FilaProtocol
import Foundation

public extension FileOperations {
    /// Atomically replaces `target` with same-directory `temporary`, carrying over original metadata.
    func replaceItem(at target: String, withTemporary temporary: String, permissions: mode_t? = nil) throws {
        let destination = try resolveForDestruction(target)
        let source = try resolveForDestruction(temporary)
        guard FilaPath.directory(of: source) == FilaPath.directory(of: destination) else {
            throw FilaFailure(code: .invalidRequest, systemError: EXDEV, path: temporary)
        }

        let directory = try filaOpenDirectory(FilaPath.directory(of: destination))
        defer { close(directory) }
        let sourceName = FilaPath.name(of: source)
        let destinationName = FilaPath.name(of: destination)

        let descriptor = openat(directory, sourceName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw FilaFailure(errno: errno, path: source) }
        defer { close(descriptor) }
        var staged = stat()
        guard fstat(descriptor, &staged) == 0 else { throw FilaFailure(errno: errno, path: source) }
        guard staged.st_mode & S_IFMT == S_IFREG else { throw FilaFailure(errno: EINVAL, path: source) }

        var found = stat()
        let exists = fstatat(directory, destinationName, &found, AT_SYMLINK_NOFOLLOW) == 0
        if !exists, errno != ENOENT { throw FilaFailure(errno: errno, path: destination) }
        let original = exists ? found : nil
        if let original {
            guard original.st_mode & S_IFMT != S_IFDIR else { throw FilaFailure(errno: EISDIR, path: destination) }
            guard original.st_mode & S_IFMT != S_IFLNK else { throw FilaFailure(errno: ELOOP, path: destination) }
            _ = try resolveForWrite(source, changesInode: true)
            let existing = openat(directory, destinationName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard existing >= 0 else { throw FilaFailure(errno: errno, path: destination) }
            defer { close(existing) }
            try filaCheck(destination) {
                fcopyfile(existing, descriptor, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR))
            }
            // Owner before mode because chown clears setuid/setgid.
            if staged.st_uid != original.st_uid || staged.st_gid != original.st_gid {
                if geteuid() == 0 {
                    try filaCheck(source) { fchown(descriptor, original.st_uid, original.st_gid) }
                } else if fchown(descriptor, original.st_uid, original.st_gid) != 0, errno != EPERM {
                    throw FilaFailure(errno: errno, path: source)
                }
            }
            try filaCheck(source) { fchmod(descriptor, original.st_mode & 0o7777) }
            // Preserve creation time; leave mtime as the save's own time.
            var request = attrlist()
            request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            request.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
            var created = original.st_birthtimespec
            _ = fsetattrlist(descriptor, &request, &created, MemoryLayout<timespec>.size, 0)
        } else if permissions == nil {
            _ = try resolveForWrite(source, changesInode: true)
            try filaApplyAttributes(.newItemDefaults, to: sourceName, in: directory, path: source, flags: nil)
        }

        if let permissions {
            _ = try resolveForWrite(source, changesInode: true)
            try filaCheck(source) { fchmod(descriptor, permissions) }
        }

        while fsync(descriptor) != 0 {
            if errno != EINTR { throw FilaFailure(errno: errno, path: source) }
        }
        try filaCheck(destination) { renameat(directory, sourceName, directory, destinationName) }

        // Restore BSD flags after rename so uchg/schg does not block publication.
        if let original, original.st_flags != 0, original.st_flags != staged.st_flags {
            if geteuid() == 0 {
                try filaCheck(destination) { fchflags(descriptor, original.st_flags) }
            } else if fchflags(descriptor, original.st_flags) != 0, errno != EPERM {
                throw FilaFailure(errno: errno, path: destination)
            }
        }
    }
}
