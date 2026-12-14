import Darwin
import FilaFileOps
import FilaLog
import FilaProtocol
import Foundation

public final class DirectoryDescriptor: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    public init(descriptor: Int32) { self.descriptor = descriptor }

    public var fileDescriptor: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return descriptor
    }

    func close() {
        lock.lock()
        let open = descriptor
        descriptor = -1
        lock.unlock()
        if open >= 0 { Darwin.close(open) }
    }

    deinit { close() }
}

/// Streams directory entries in-process via `getattrlistbulk(2)` over a daemon-opened fd.
public enum DirectoryBulkReader {
    private static let bufferByteCount = 64 * 1024

    public static func entries(
        in directory: DirectoryDescriptor,
        path: String,
        limit: Int = .max,
        resolveLink: (@Sendable (_ name: String) async -> FileKind?)? = nil,
    ) -> AsyncThrowingStream<[FileNode], Error> {
        AsyncThrowingStream(bufferingPolicy: .unbounded) { continuation in
            let task = Task.detached(priority: .userInitiated) {
                defer { directory.close() }
                let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferByteCount, alignment: 8)
                defer { buffer.deallocate() }
                do {
                    var yielded = 0
                    while !Task.isCancelled, yielded <= limit {
                        guard var batch = try read(directory.fileDescriptor, path: path, into: buffer) else { break }
                        guard !batch.isEmpty else { continue }
                        if let resolveLink { await resolve(&batch, through: resolveLink) }
                        guard !Task.isCancelled else { break }
                        continuation.yield(batch.map(\.node))
                        yielded += batch.count
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private struct Entry {
        var node: FileNode
        var followRefused = false
    }

    private static func resolve(_ batch: inout [Entry], through resolveLink: @escaping @Sendable (String) async -> FileKind?) async {
        let refused = batch.indices.filter { batch[$0].followRefused }
        guard !refused.isEmpty else { return }
        let names = refused.map { batch[$0].node.name }
        let kinds = await withTaskGroup(of: (Int, FileKind?).self, returning: [Int: FileKind?].self) { group in
            var next = 0
            func start() {
                guard next < names.count else { return }
                let index = next
                next += 1
                group.addTask { await (index, resolveLink(names[index])) }
            }
            for _ in 0 ..< 4 { start() }
            var kinds: [Int: FileKind?] = [:]
            while let (index, kind) = await group.next() {
                kinds[index] = kind
                start()
            }
            return kinds
        }
        for (position, index) in refused.enumerated() {
            batch[index].node.link?.resolvedKind = kinds[position] ?? nil
        }
    }

    private static func read(_ descriptor: Int32, path: String, into buffer: UnsafeMutableRawPointer) throws -> [Entry]? {
        guard descriptor >= 0 else { throw FilaFailure(errno: EBADF, path: path) }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = group([
            bit(ATTR_CMN_RETURNED_ATTRS), bit(ATTR_CMN_ERROR), bit(ATTR_CMN_NAME), bit(ATTR_CMN_OBJTYPE),
            bit(ATTR_CMN_CRTIME), bit(ATTR_CMN_MODTIME), bit(ATTR_CMN_ACCTIME),
            bit(ATTR_CMN_OWNERID), bit(ATTR_CMN_GRPID), bit(ATTR_CMN_ACCESSMASK), bit(ATTR_CMN_FLAGS), bit(ATTR_CMN_FILEID),
        ])
        request.dirattr = group([
            bit(ATTR_DIR_LINKCOUNT), bit(ATTR_DIR_MOUNTSTATUS), bit(ATTR_DIR_ALLOCSIZE), bit(ATTR_DIR_DATALENGTH),
        ])
        request.fileattr = group([bit(ATTR_FILE_LINKCOUNT), bit(ATTR_FILE_ALLOCSIZE), bit(ATTR_FILE_DATALENGTH)])

        var count: Int32
        var error: Int32 = 0
        repeat {
            count = getattrlistbulk(
                descriptor, &request, buffer, bufferByteCount, UInt64(FSOPT_NOFOLLOW | FSOPT_PACK_INVAL_ATTRS),
            )
            error = count < 0 ? Darwin.errno : 0
        } while error == EINTR && !Task.isCancelled
        guard count >= 0 else {
            if error == EINTR { return nil }
            throw FilaFailure(errno: error, path: path)
        }
        guard count > 0 else { return nil }

        var entries: [Entry] = []
        entries.reserveCapacity(Int(count))
        var unreadable = 0
        let end = buffer + bufferByteCount
        var cursor = buffer
        for index in 0 ..< Int(count) {
            let start = cursor
            guard start + MemoryLayout<UInt32>.size <= end else { unreadable += Int(count) - index; break }
            let length = Int(cursor.loadUnaligned(as: UInt32.self))
            guard length >= MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size, start + length <= end else {
                unreadable += Int(count) - index
                break
            }
            cursor = start + length
            switch parse(start + MemoryLayout<UInt32>.size, upTo: cursor, in: descriptor, of: path) {
            case let .entry(entry): entries.append(entry)
            case .removed: break
            case .unreadable: unreadable += 1
            }
        }
        if unreadable > 0 {
            FilaLog.verbose("list \(path): \(unreadable) of \(count) entries not readable through getattrlistbulk")
            if entries.isEmpty { throw FilaFailure(errno: ENOTSUP, path: path) }
        }
        return entries
    }

    private enum Parsed {
        case entry(Entry)
        case removed
        case unreadable
    }

    /// Parses one `FSOPT_PACK_INVAL_ATTRS` entry and verifies the cursor lands exactly on the variable-length name.
    private static func parse(
        _ base: UnsafeMutableRawPointer, upTo end: UnsafeMutableRawPointer, in descriptor: Int32, of path: String,
    ) -> Parsed {
        var field = base
        let returned = field.loadUnaligned(as: attribute_set_t.self)
        field += MemoryLayout<attribute_set_t>.size
        if returned.has(common: ATTR_CMN_ERROR) {
            guard field + MemoryLayout<UInt32>.size <= end else { return .unreadable }
            let error = field.loadUnaligned(as: UInt32.self)
            field += MemoryLayout<UInt32>.size
            if error != 0 { return .removed }
        }
        guard returned.has(common: ATTR_CMN_NAME), returned.has(common: ATTR_CMN_OBJTYPE) else { return .unreadable }
        let namePosition = field
        guard field + MemoryLayout<attrreference_t>.size + MemoryLayout<fsobj_type_t>.size <= end else { return .unreadable }
        let reference = field.loadUnaligned(as: attrreference_t.self)
        field += MemoryLayout<attrreference_t>.size
        let kind = FileKind(objectType: field.loadUnaligned(as: fsobj_type_t.self))
        field += MemoryLayout<fsobj_type_t>.size
        let isDirectory = kind == .directory
        let fixedByteCount = MemoryLayout<attrreference_t>.size + MemoryLayout<fsobj_type_t>.size
            + 3 * MemoryLayout<timespec>.size + 4 * MemoryLayout<UInt32>.size + MemoryLayout<UInt64>.size
            + (isDirectory ? 2 * MemoryLayout<UInt32>.size + 2 * MemoryLayout<Int64>.size
                : MemoryLayout<UInt32>.size + 2 * MemoryLayout<Int64>.size)
        guard namePosition + fixedByteCount <= end else { return .unreadable }
        let nameStart = namePosition + Int(reference.attr_dataoffset)
        let nameByteCount = Int(reference.attr_length)
        guard nameStart == namePosition + fixedByteCount, nameByteCount > 0, nameStart + nameByteCount <= end else {
            return .unreadable
        }
        let nameBytes = UnsafeRawBufferPointer(start: nameStart, count: nameByteCount)
        let name = String(decoding: nameBytes.prefix { $0 != 0 }, as: UTF8.self)
        guard !name.isEmpty else { return .unreadable }

        var created = nextTime(&field, valid: returned.has(common: ATTR_CMN_CRTIME))
        var modified = nextTime(&field, valid: returned.has(common: ATTR_CMN_MODTIME))
        var accessed = nextTime(&field, valid: returned.has(common: ATTR_CMN_ACCTIME))
        var owner = next(&field, as: UInt32.self, valid: returned.has(common: ATTR_CMN_OWNERID))
        var group = next(&field, as: UInt32.self, valid: returned.has(common: ATTR_CMN_GRPID))
        var access = next(&field, as: UInt32.self, valid: returned.has(common: ATTR_CMN_ACCESSMASK))
        var flags = next(&field, as: UInt32.self, valid: returned.has(common: ATTR_CMN_FLAGS))
        var inode = next(&field, as: UInt64.self, valid: returned.has(common: ATTR_CMN_FILEID))
        var links: UInt32
        var allocated: Int64
        var size: Int64
        var isMountPoint = false
        if isDirectory {
            links = next(&field, as: UInt32.self, valid: returned.has(directory: ATTR_DIR_LINKCOUNT))
            let mountStatus = next(&field, as: UInt32.self, valid: returned.has(directory: ATTR_DIR_MOUNTSTATUS))
            isMountPoint = mountStatus & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0
            allocated = next(&field, as: Int64.self, valid: returned.has(directory: ATTR_DIR_ALLOCSIZE))
            size = next(&field, as: Int64.self, valid: returned.has(directory: ATTR_DIR_DATALENGTH))
        } else {
            links = next(&field, as: UInt32.self, valid: returned.has(file: ATTR_FILE_LINKCOUNT))
            allocated = next(&field, as: Int64.self, valid: returned.has(file: ATTR_FILE_ALLOCSIZE))
            size = next(&field, as: Int64.self, valid: returned.has(file: ATTR_FILE_DATALENGTH))
        }
        if isMountPoint {
            // `getattrlistbulk` describes the covered stub; `fstatat` reports the mounted volume root.
            var mounted = stat()
            if fstatat(descriptor, name, &mounted, 0) == 0 {
                created = seconds(mounted.st_birthtimespec)
                modified = seconds(mounted.st_mtimespec)
                accessed = seconds(mounted.st_atimespec)
                owner = mounted.st_uid
                group = mounted.st_gid
                access = UInt32(mounted.st_mode)
                flags = mounted.st_flags
                inode = mounted.st_ino
                links = UInt32(mounted.st_nlink)
                allocated = Int64(mounted.st_blocks) * 512
                size = Int64(mounted.st_size)
            } else {
                let refused = FilaFailure(errno: Darwin.errno, path: (path as NSString).appendingPathComponent(name))
                FilaLog.verbose("list \(path): mount point \(name) described as the directory it covers, \(FilaLog.describe(refused))")
            }
        }

        let (link, followRefused) = kind == .symbolicLink ? readLink(name, in: descriptor) : (nil, false)
        let node = FileNode(
            name: name,
            kind: kind,
            size: size,
            allocatedSize: allocated,
            modified: modified,
            created: created,
            accessed: accessed,
            mode: mode_t(access & 0o7777) | kind.typeBits,
            ownerID: owner,
            groupID: group,
            systemFlags: flags,
            linkCount: UInt64(links),
            inode: inode,
            link: link,
        )
        return .entry(Entry(node: node, followRefused: followRefused))
    }

    private static func seconds(_ time: timespec) -> Double {
        Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }

    private static func readLink(_ name: String, in descriptor: Int32) -> (SymbolicLink?, Bool) {
        var target = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = target.withUnsafeMutableBufferPointer { readlinkat(descriptor, name, $0.baseAddress, $0.count - 1) }
        guard length >= 0 else { return (nil, false) }
        target[length] = 0
        var resolved = stat()
        if fstatat(descriptor, name, &resolved, 0) == 0 {
            return (SymbolicLink(target: String(cString: target), resolvedKind: FileKind(modeBits: resolved.st_mode)), false)
        }
        return (SymbolicLink(target: String(cString: target), resolvedKind: nil), Darwin.errno == EACCES || Darwin.errno == EPERM)
    }

    private static func bit(_ attribute: some BinaryInteger) -> attrgroup_t { attrgroup_t(truncatingIfNeeded: attribute) }
    private static func group(_ attributes: [attrgroup_t]) -> attrgroup_t { attributes.reduce(0, |) }

    private static func nextTime(_ field: inout UnsafeMutableRawPointer, valid: Bool) -> Double {
        let seconds = field.loadUnaligned(as: Int.self)
        let nanoseconds = field.loadUnaligned(fromByteOffset: MemoryLayout<Int>.size, as: Int.self)
        field += MemoryLayout<timespec>.size
        return valid ? Double(seconds) + Double(nanoseconds) / 1_000_000_000 : 0
    }

    private static func next<T: FixedWidthInteger>(_ field: inout UnsafeMutableRawPointer, as _: T.Type, valid: Bool) -> T {
        let value = field.loadUnaligned(as: T.self)
        field += MemoryLayout<T>.size
        return valid ? value : 0
    }
}

private extension attribute_set_t {
    func has(common attribute: some BinaryInteger) -> Bool { commonattr & attrgroup_t(truncatingIfNeeded: attribute) != 0 }
    func has(directory attribute: some BinaryInteger) -> Bool { dirattr & attrgroup_t(truncatingIfNeeded: attribute) != 0 }
    func has(file attribute: some BinaryInteger) -> Bool { fileattr & attrgroup_t(truncatingIfNeeded: attribute) != 0 }
}

extension FileKind {
    init(objectType: fsobj_type_t) {
        switch objectType {
        case 1: self = .regular
        case 2: self = .directory
        case 3: self = .blockDevice
        case 4: self = .characterDevice
        case 5: self = .symbolicLink
        case 6: self = .socket
        case 7: self = .fifo
        default: self = .unknown
        }
    }

    var typeBits: mode_t {
        switch self {
        case .regular: S_IFREG
        case .directory: S_IFDIR
        case .symbolicLink: S_IFLNK
        case .fifo: S_IFIFO
        case .socket: S_IFSOCK
        case .blockDevice: S_IFBLK
        case .characterDevice: S_IFCHR
        case .unknown: 0
        }
    }
}
