import Darwin
import FilaProtocol
import Foundation

public extension FileOperations {
    func details(of path: String) throws -> FileDetails {
        let resolved = try FilaPath.canonical(path)
        var metadata = stat()
        guard lstat(resolved, &metadata) == 0 else { throw FilaFailure(errno: Darwin.errno, path: resolved) }
        return FileDetails(
            path: resolved,
            node: FileNode(name: FilaPath.name(of: resolved), metadata: metadata, at: AT_FDCWD, named: resolved),
            extendedAttributes: filaExtendedAttributeList(at: resolved),
            hasAccessControlList: filaHasAccessControlList(at: resolved),
            isDestructionProtected: isDestructionProtected(resolved),
        )
    }

    func volumeInfo(for path: String) throws -> VolumeInfo {
        let resolved = try FilaPath.canonical(path)
        var volume = statfs()
        guard statfs(resolved, &volume) == 0 else { throw FilaFailure(errno: Darwin.errno, path: resolved) }
        var metadata = stat()
        guard lstat(resolved, &metadata) == 0 else { throw FilaFailure(errno: Darwin.errno, path: resolved) }
        return VolumeInfo(
            mountPoint: filaText(volume.f_mntonname),
            deviceName: filaText(volume.f_mntfromname),
            filesystemType: filaText(volume.f_fstypename),
            totalByteCount: Int64(volume.f_blocks) * Int64(volume.f_bsize),
            availableByteCount: Int64(volume.f_bavail) * Int64(volume.f_bsize),
            isReadOnly: volume.f_flags & UInt32(MNT_RDONLY) != 0,
            deviceIdentifier: UInt64(UInt32(bitPattern: metadata.st_dev)),
            ownerUID: volume.f_owner,
        )
    }

    func open(_ path: String, flags: Int32, mode: mode_t) throws -> Int32 {
        let writes = flags & (O_ACCMODE | O_CREAT | O_TRUNC | O_APPEND) != 0
        if writes, writableRoot != nil {
            let resolved = try resolveForWrite(path, changesInode: true)
            return try filaCheck(resolved) { Darwin.open(resolved, flags | O_NOFOLLOW, mode) }
        }
        let resolved = try FilaPath.canonical(path)
        // O_NONBLOCK prevents opening a FIFO from wedging the daemon's control queue.
        return try filaCheck(resolved) { Darwin.open(resolved, writes ? flags : flags | O_NONBLOCK, mode) }
    }

    func extendedAttribute(_ name: String, at path: String) throws -> Data {
        let resolved = try FilaPath.canonical(path)
        let size = getxattr(resolved, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { throw FilaFailure(errno: Darwin.errno, path: resolved) }
        guard size <= FilaProtocol.maximumExtendedAttributeByteCount else {
            throw FilaFailure(code: .operationFailed, systemError: E2BIG, path: resolved)
        }
        guard size > 0 else { return Data() }

        var value = Data(count: size)
        let read = value.withUnsafeMutableBytes { getxattr(resolved, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        guard read >= 0 else { throw FilaFailure(errno: Darwin.errno, path: resolved) }
        return Data(value.prefix(read))
    }
}

extension FileNode {
    init(name: String, metadata: stat, at directory: Int32, named entry: String) {
        let kind = FileKind(modeBits: metadata.st_mode)
        self.init(
            name: name,
            kind: kind,
            size: Int64(metadata.st_size),
            allocatedSize: Int64(metadata.st_blocks) * 512,
            modified: filaSeconds(metadata.st_mtimespec),
            created: filaSeconds(metadata.st_birthtimespec),
            accessed: filaSeconds(metadata.st_atimespec),
            mode: metadata.st_mode,
            ownerID: metadata.st_uid,
            groupID: metadata.st_gid,
            systemFlags: metadata.st_flags,
            linkCount: UInt64(metadata.st_nlink),
            inode: metadata.st_ino,
            link: kind == .symbolicLink ? filaReadSymbolicLink(directory, entry) : nil,
        )
    }
}

func filaSeconds(_ time: timespec) -> Double {
    Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
}

func filaReadSymbolicLink(_ directory: Int32, _ entry: String) -> SymbolicLink? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let length = buffer.withUnsafeMutableBufferPointer { readlinkat(directory, entry, $0.baseAddress, $0.count - 1) }
    guard length >= 0 else { return nil }
    buffer[length] = 0
    var resolved = stat()
    let kind = fstatat(directory, entry, &resolved, 0) == 0 ? FileKind(modeBits: resolved.st_mode) : nil
    return SymbolicLink(target: String(cString: buffer), resolvedKind: kind)
}

func filaExtendedAttributeList(at path: String) -> [ExtendedAttribute] {
    let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
    guard size > 0 else { return [] }
    var names = [CChar](repeating: 0, count: size)
    let written = names.withUnsafeMutableBufferPointer { listxattr(path, $0.baseAddress, size, XATTR_NOFOLLOW) }
    guard written > 0 else { return [] }

    var attributes: [ExtendedAttribute] = []
    var start = 0
    for index in 0 ..< written where names[index] == 0 {
        if index > start {
            let name = String(cString: Array(names[start ..< index]) + [0])
            attributes.append(ExtendedAttribute(
                name: name,
                byteCount: Int64(max(0, getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW))),
            ))
        }
        start = index + 1
    }
    return attributes
}

func filaHasAccessControlList(at path: String) -> Bool {
    guard let list = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return false }
    acl_free(UnsafeMutableRawPointer(list))
    return true
}

public func filaText(_ field: some Any) -> String {
    withUnsafeBytes(of: field) { raw in
        guard let base = raw.baseAddress else { return "" }
        return String(cString: base.assumingMemoryBound(to: CChar.self))
    }
}
