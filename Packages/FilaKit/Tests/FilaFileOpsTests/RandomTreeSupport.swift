import CRemoveFile
import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation

struct HuntRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func huntUnlock(_ root: String) {
    var stack = [root]
    while let path = stack.popLast() {
        var info = stat()
        guard lstat(path, &info) == 0 else { continue }
        if info.st_flags != 0 { _ = lchflags(path, 0) }
        guard info.st_mode & S_IFMT == S_IFDIR else { continue }
        _ = chmod(path, (info.st_mode & 0o7777) | S_IRWXU)
        guard let handle = opendir(path) else { continue }
        defer { closedir(handle) }
        while let entry = readdir(handle) {
            let name = String(cString: filaEntryName(entry))
            if name != ".", name != ".." { stack.append(path + "/" + name) }
        }
    }
}

let huntCanAttachVolumes: Bool = HuntScratch("attach-probe").mountVolume("probe", megabytes: 20) != nil

@discardableResult
func huntRun(_ tool: String, _ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return -1 }
    process.waitUntilExit()
    return process.terminationStatus
}

func huntDetach(_ mountPoint: String) {
    huntUnlock(mountPoint)
    if huntRun("/usr/bin/hdiutil", ["detach", "-quiet", mountPoint]) != 0 {
        huntRun("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mountPoint])
    }
}

struct HuntEntry: Equatable, CustomStringConvertible {
    var kind: mode_t, mode: mode_t, uid: uid_t, gid: gid_t, flags: UInt32, mtime: Int
    var content: [UInt8]?, linkTarget: String?, xattrs: [String: [UInt8]], acl: String?

    var description: String {
        "kind=\(String(kind, radix: 8)) mode=\(String(mode, radix: 8)) flags=\(String(flags, radix: 16)) size=\(content?.count ?? -1) link=\(linkTarget ?? "-") xattrs=\(xattrs.keys.sorted()) acl=\(acl != nil)"
    }
}

let huntComparableFlags = UInt32(UF_NODUMP | UF_IMMUTABLE | UF_APPEND | UF_HIDDEN)

func huntXattrs(_ path: String, ignoring: Set<String>) -> [String: [UInt8]] {
    let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
    guard size > 0 else { return [:] }
    var names = [CChar](repeating: 0, count: size)
    let written = names.withUnsafeMutableBufferPointer { listxattr(path, $0.baseAddress, size, XATTR_NOFOLLOW) }
    guard written > 0 else { return [:] }
    var result: [String: [UInt8]] = [:], start = 0
    for index in 0 ..< written where names[index] == 0 {
        defer { start = index + 1 }
        guard index > start else { continue }
        let name = String(cString: Array(names[start ..< index]) + [0])
        if ignoring.contains(name) { continue }
        let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard length >= 0 else { continue }
        var value = [UInt8](repeating: 0, count: length)
        let read = value.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, length, 0, XATTR_NOFOLLOW) }
        result[name] = Array(value.prefix(max(0, read)))
    }
    return result
}

func huntACL(_ path: String) -> String? {
    guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return nil }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard let text = acl_to_text(acl, nil) else { return nil }
    defer { acl_free(text) }
    return String(cString: text)
}

func huntReadAll(_ path: String) -> [UInt8]? {
    let fd = open(path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var bytes: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if count <= 0 { break }
        bytes += buffer[0 ..< count]
    }
    return bytes
}

func huntSnapshot(_ root: String, ignoringXattrs: Set<String> = [], includeRootFlags: Bool = true) -> [String: HuntEntry] {
    var result: [String: HuntEntry] = [:]
    func visit(_ path: String, _ relative: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        let kind = info.st_mode & S_IFMT
        var entry = HuntEntry(
            kind: kind, mode: info.st_mode & 0o7777, uid: info.st_uid, gid: info.st_gid,
            flags: (!includeRootFlags && relative.isEmpty) ? 0 : (info.st_flags & huntComparableFlags),
            mtime: info.st_mtimespec.tv_sec, content: nil, linkTarget: nil,
            xattrs: huntXattrs(path, ignoring: ignoringXattrs), acl: huntACL(path),
        )
        switch kind {
        case S_IFREG:
            entry.content = huntReadAll(path)
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let length = readlink(path, &buffer, buffer.count - 1)
            if length >= 0 { buffer[length] = 0; entry.linkTarget = String(cString: buffer) }
        case S_IFDIR:
            entry.mtime = 0
            if let handle = opendir(path) {
                var names: [String] = []
                while let record = readdir(handle) {
                    let name = withUnsafeBytes(of: record.pointee.d_name) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
                    if name != ".", name != ".." { names.append(name) }
                }
                closedir(handle)
                for name in names { visit(path + "/" + name, relative.isEmpty ? name : relative + "/" + name) }
            }
        default: break
        }
        result[relative] = entry
    }
    visit(root, "")
    return result
}

func huntDiff(_ expected: [String: HuntEntry], _ actual: [String: HuntEntry]) -> [String] {
    var lines: [String] = []
    for key in Set(expected.keys).union(actual.keys).sorted() {
        switch (expected[key], actual[key]) {
        case let (e?, a?) where e != a: lines.append("changed \(key.debugDescription): \(e) -> \(a)")
        case (_?, nil): lines.append("missing \(key.debugDescription)")
        case (nil, _?): lines.append("extra \(key.debugDescription)")
        default: break
        }
    }
    return lines
}

struct HuntTreeOptions {
    var immutable = false, fifo = false, hardLinks = true, sparse = false, resourceFork = true, acl = true, longNames = true, maxDepth = 6
}

@discardableResult
func huntBuildTree(at root: String, seed: UInt64, nodes: Int, options: HuntTreeOptions = HuntTreeOptions()) -> Int {
    var random = HuntRandom(seed: seed)
    precondition(mkdir(root, 0o755) == 0 || errno == EEXIST)
    var directories = [root], files: [String] = [], immutables: [String] = [], made = 0
    func name(_ index: Int) -> String {
        if options.longNames, Int.random(in: 0 ..< 12, using: &random) == 0 {
            let stem = "L\(index)-"
            return stem + String(repeating: "n", count: 255 - stem.utf8.count)
        }
        let pool = ["file", "Data", "é-nfc", "e\u{301}-nfd", "space name", ".hidden", "日本語", "emoji-🙂", "x"]
        return pool.randomElement(using: &random)! + "-\(index)"
    }
    for index in 0 ..< nodes {
        let parent = directories.randomElement(using: &random)!
        let depth = parent.dropFirst(root.count).split(separator: "/").count
        let path = parent + "/" + name(index)
        var choice = Int.random(in: 0 ..< 10, using: &random)
        if depth >= options.maxDepth, choice < 3 { choice = 3 }
        switch choice {
        case 0 ..< 3:
            guard mkdir(path, 0o755) == 0 else { continue }
            directories.append(path)
        case 3 ..< 7:
            let size = [0, 1, 17, 4096, 70000].randomElement(using: &random)!
            let bytes = (0 ..< size).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, [0o644, 0o600, 0o755, 0o444].randomElement(using: &random)!)
            guard fd >= 0 else { continue }
            _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            close(fd)
            files.append(path)
            let value = Array("v\(random.next())".utf8)
            _ = value.withUnsafeBytes { setxattr(path, "wiki.qaq.hunt.\(index % 3)", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
            if options.resourceFork, Int.random(in: 0 ..< 6, using: &random) == 0 {
                var fork = [UInt8](repeating: 0, count: 100_000)
                for i in stride(from: 0, to: fork.count, by: 97) { fork[i] = UInt8(truncatingIfNeeded: i) }
                _ = fork.withUnsafeBytes { setxattr(path, XATTR_RESOURCEFORK_NAME, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
            }
            if Int.random(in: 0 ..< 5, using: &random) == 0 { _ = lchflags(path, UInt32(UF_HIDDEN | UF_NODUMP)) }
            if options.acl, Int.random(in: 0 ..< 8, using: &random) == 0 { huntSetACL(path) }
            if options.immutable, Int.random(in: 0 ..< 8, using: &random) == 0 { immutables.append(path) }
        case 7:
            let targets = ["missing", "../", "/private/tmp", "self-\(index)", files.last.map { ($0 as NSString).lastPathComponent } ?? "x"]
            let target = targets.randomElement(using: &random)!
            _ = symlink(target == "self-\(index)" ? path : target, path)
        case 8:
            if options.hardLinks, let existing = files.randomElement(using: &random) {
                _ = link(existing, path)
            } else if options.sparse {
                let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
                guard fd >= 0 else { continue }
                _ = lseek(fd, 8 * 1024 * 1024, SEEK_SET)
                _ = "tail".withCString { write(fd, $0, 4) }
                close(fd)
            }
        default:
            _ = options.fifo ? mkfifo(path, 0o644) : mkdir(path, 0o700)
        }
        made += 1
    }
    for path in immutables { _ = lchflags(path, UInt32(UF_IMMUTABLE)) }
    return made
}

func huntSetACL(_ path: String) {
    var acl = acl_init(1)
    defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
    var entry: acl_entry_t?
    guard acl_create_entry(&acl, &entry) == 0, let access = entry,
          var identity = UUID(uuidString: "FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000")?.uuid
    else { return }
    _ = acl_set_tag_type(access, ACL_EXTENDED_ALLOW)
    _ = acl_set_qualifier(access, &identity)
    _ = acl_set_permset_mask_np(access, UInt64(ACL_READ_DATA.rawValue))
    _ = acl_set_link_np(path, ACL_TYPE_EXTENDED, acl)
}

func huntRunJob(_ request: JobRequest, _ operations: FileOperations, report: @escaping (FileJob, JobProgress) -> Void = { _, _ in }) -> FilaFailure {
    let job = FileJob(request: request, operations: operations)
    return job.run { report(job, $0) }
}

func huntLeftoverTemporaries(in directory: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).filter {
        $0.hasPrefix(".fila-copy-") || $0.hasPrefix(".fila-provider-")
    }
}

let huntTrashAttributes: Set<String> = [FilaTrash.originAttribute, FilaTrash.jobAttribute]
