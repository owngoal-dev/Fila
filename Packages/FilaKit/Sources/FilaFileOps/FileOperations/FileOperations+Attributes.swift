import Darwin
import FilaProtocol
import Foundation

public extension FileOperations {
    @discardableResult
    func setAttributes(_ change: AttributeChange, at path: String) throws -> AttributeOutcome {
        let resolved = try resolveForWrite(path, changesInode: true)
        let (directory, name) = filaSplit(resolved)
        return try filaWithDirectory(directory) { parent in
            var metadata = stat()
            guard fstatat(parent, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw FilaFailure(errno: Darwin.errno, path: resolved)
            }
            try filaApplyAttributes(change, to: name, in: parent, path: resolved, flags: change.systemFlags)

            guard change.isRecursive, metadata.st_mode & S_IFMT == S_IFDIR else { return AttributeOutcome() }
            // Propagate only toggled flag bits to descendants, matching chflags(1).
            let flags = change.systemFlags.map { word in
                FilaFlagChange(set: word & ~metadata.st_flags, clear: metadata.st_flags & ~word)
            }
            let skipped = try filaApplyAttributesBeneath(change, flags: flags, of: name, in: parent, path: resolved, operations: self)
            return AttributeOutcome(unchangedSharedFiles: skipped)
        }
    }
}

func filaApplyAttributes(
    _ change: AttributeChange,
    to name: String,
    in directory: Int32,
    path: String,
    flags: UInt32?,
) throws {
    if change.ownerID != nil || change.groupID != nil {
        try filaCheck(path) { fchownat(directory, name, change.ownerID ?? uid_t.max, change.groupID ?? gid_t.max, AT_SYMLINK_NOFOLLOW) }
    }
    // Apply mode after chown because chown clears setuid/setgid.
    if let mode = change.mode {
        try filaCheck(path) { fchmodat(directory, name, mode, AT_SYMLINK_NOFOLLOW) }
    }
    if change.modified != nil || change.accessed != nil {
        let unchanged = timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
        let times = try [
            change.accessed.map(filaTimeSpec) ?? unchanged,
            change.modified.map(filaTimeSpec) ?? unchanged,
        ]
        try filaCheck(path) { utimensat(directory, name, times, AT_SYMLINK_NOFOLLOW) }
    }
    if let attribute = change.extendedAttribute {
        // xattr syscalls lack `*at` forms; confirm the path still resolves to the pinned directory.
        try filaWithDirectory(FilaPath.directory(of: path)) { current in
            var held = stat()
            var found = stat()
            guard fstat(directory, &held) == 0, fstat(current, &found) == 0,
                  held.st_dev == found.st_dev, held.st_ino == found.st_ino
            else { throw FilaFailure(errno: ENOENT, path: path) }
        }
        if let value = attribute.value {
            try filaCheck(path) {
                value.withUnsafeBytes { setxattr(path, attribute.name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
            }
        } else {
            try filaCheck(path) { removexattr(path, attribute.name, XATTR_NOFOLLOW) }
        }
    }
    // Apply flags last so setting uchg/schg does not block earlier changes in the same request.
    if let flags {
        try filaSetFlags(flags, of: name, in: directory, path: path)
    }
}

/// Uses `setattrlistat` because `fchflagsat` is unavailable on iOS 15.
func filaSetFlags(_ flags: UInt32, of name: String, in directory: Int32, path: String) throws {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.commonattr = attrgroup_t(ATTR_CMN_FLAGS)
    var word = flags
    try filaCheck(path) {
        setattrlistat(directory, name, &request, &word, MemoryLayout<UInt32>.size, UInt32(FSOPT_NOFOLLOW))
    }
}

struct FilaFlagChange {
    var set: UInt32
    var clear: UInt32
}

private let filaMaximumWalkDepth = 256

private func filaApplyAttributesBeneath(
    _ change: AttributeChange,
    flags: FilaFlagChange?,
    of root: String,
    in parent: Int32,
    path: String,
    operations: FileOperations,
) throws -> Int {
    var skipped = 0
    var stack: [(handle: UnsafeMutablePointer<DIR>, path: String)] = []
    defer { for level in stack { closedir(level.handle) } }

    func descend(into name: String, in directory: Int32, path: String) throws {
        guard stack.count < filaMaximumWalkDepth else {
            throw FilaFailure(code: .operationFailed, systemError: ELOOP, path: path)
        }
        let descriptor = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw FilaFailure(errno: Darwin.errno, path: path) }
        guard let handle = fdopendir(descriptor) else {
            let code = Darwin.errno
            close(descriptor)
            throw FilaFailure(errno: code, path: path)
        }
        stack.append((handle, path))
    }

    try descend(into: root, in: parent, path: path)
    while let level = stack.last {
        Darwin.errno = 0
        guard let record = readdir(level.handle) else {
            let code = Darwin.errno
            guard code == 0 else { throw FilaFailure(errno: code, path: level.path) }
            closedir(level.handle)
            stack.removeLast()
            continue
        }
        let directory = dirfd(level.handle)
        guard let child = filaChild(record, in: directory) else { continue }
        let path = FilaPath.join(level.path, child.name)
        try operations.requireUnshared(child.metadata, path: path)
        // Skip hard-linked files so recursive root chown cannot hand over files linked from outside.
        if child.metadata.st_mode & S_IFMT != S_IFDIR, child.metadata.st_nlink > 1 {
            skipped += 1
            continue
        }

        let word = flags.map { (child.metadata.st_flags | $0.set) & ~$0.clear }
        try filaApplyAttributes(
            change,
            to: child.name,
            in: directory,
            path: path,
            flags: word == child.metadata.st_flags ? nil : word,
        )
        if child.metadata.st_mode & S_IFMT == S_IFDIR {
            try descend(into: child.name, in: directory, path: path)
        }
    }
    return skipped
}

func filaTimeSpec(_ seconds: Double) throws -> timespec {
    let whole = seconds.rounded(.down)
    guard let second = __darwin_time_t(exactly: whole) else {
        throw FilaFailure(code: .invalidRequest, systemError: EINVAL)
    }
    return timespec(tv_sec: second, tv_nsec: Int((seconds - whole) * 1_000_000_000))
}
