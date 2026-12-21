import CommonCrypto
import Darwin
import FilaProtocol
import Foundation

/// Verifies that a client executable is either the canonical installed app binary (fast path)
/// or an exact, owner-verified container mirror of the installed `.app` bundle.
public final class BundleMirrorVerifier: @unchecked Sendable {
    public static let defaultContainerAppsRoot = "/private/var/containers/Bundle/Application"

    private static let maxDirectoryDepth = 64
    private static let maxSymlinkHops = 16
    private static let maxCacheEntries = 8
    private static let hashChunkByteCount = 64 * 1024

    private struct CacheKey: Hashable {
        let installedBundlePath: String
        let containerBundlePath: String
    }

    private struct DirectoryMetadata: Equatable {
        let device: dev_t
        let inode: ino_t
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let mode: mode_t
        let owner: uid_t

        init(stat info: stat) {
            device = info.st_dev
            inode = info.st_ino
            mtimeSeconds = info.st_mtimespec.tv_sec
            mtimeNanoseconds = info.st_mtimespec.tv_nsec
            mode = info.st_mode
            owner = info.st_uid
        }
    }

    private enum EntryKind: Equatable {
        case directory
        case regularFile
        case symlink(target: String)
    }

    private struct EntrySnapshot: Equatable {
        let relativePath: String
        let kind: EntryKind
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let mode: mode_t
        let owner: uid_t

        init(relativePath: String, kind: EntryKind, stat info: stat) {
            self.relativePath = relativePath
            self.kind = kind
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            mtimeSeconds = info.st_mtimespec.tv_sec
            mtimeNanoseconds = info.st_mtimespec.tv_nsec
            mode = info.st_mode
            owner = info.st_uid
        }
    }

    private struct BundleTreeSnapshot: Equatable {
        let root: DirectoryMetadata
        let entries: [EntrySnapshot]
    }

    private struct CachedSnapshot: Equatable {
        let installed: BundleTreeSnapshot
        let container: BundleTreeSnapshot
    }

    private let installedClientPaths: [String]
    private let containerAppsRoot: String
    private let trustedOwner: uid_t
    private let lock = NSLock()
    private var cache: [CacheKey: CachedSnapshot] = [:]

    // Internal counters observed by unit tests to verify cache hits and re-hashing.
    private var _cacheHitCount = 0
    private var _hashedFileCount = 0

    var cacheHitCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _cacheHitCount
    }

    var hashedFileCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _hashedFileCount
    }

    public init(
        installedClientPaths: [String],
        containerAppsRoot: String = BundleMirrorVerifier.defaultContainerAppsRoot,
        trustedOwner: uid_t = 0,
    ) {
        self.installedClientPaths = installedClientPaths
        self.containerAppsRoot = containerAppsRoot
        self.trustedOwner = trustedOwner
    }

    /// Returns `true` if `clientPath` is a trusted installed executable (fast path) or a verified container mirror.
    public func isTrustedClientExecutable(at clientPath: String) -> Bool {
        guard Self.isCleanAbsolutePath(clientPath, allowTrailingSlash: false) else { return false }

        // Reject direct symlinks at the executable or its enclosing `.app` bundle.
        var leafStat = stat()
        guard lstat(clientPath, &leafStat) == 0,
              leafStat.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return false }
        var parentStat = stat()
        guard lstat(FilaPath.directory(of: clientPath), &parentStat) == 0,
              parentStat.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              let resolvedClientPath = try? FilaPath.resolve(clientPath) else { return false }

        let resolvedInstalledPaths = installedClientPaths.compactMap { try? FilaPath.resolve($0) }
        guard !resolvedInstalledPaths.isEmpty else { return false }

        // Fast path: exact match with canonical installed client path.
        if resolvedInstalledPaths.contains(resolvedClientPath) {
            return Self.isTrustedExecutable(at: resolvedClientPath, trustedOwner: trustedOwner, followSymlinks: true)
        }

        // Generic container-mirror fallback.
        guard let resolvedContainerRoot = try? FilaPath.resolve(containerAppsRoot) else { return false }

        for resolvedInstalledClientPath in resolvedInstalledPaths {
            let executableName = FilaPath.name(of: resolvedInstalledClientPath)
            let installedBundlePath = FilaPath.directory(of: resolvedInstalledClientPath)
            let bundleName = FilaPath.name(of: installedBundlePath)
            guard bundleName.hasSuffix(".app"), !executableName.isEmpty, let containerBundlePath = Self.matchedContainerBundlePath(
                rawExecutablePath: clientPath,
                resolvedExecutablePath: resolvedClientPath,
                resolvedContainerAppsRoot: resolvedContainerRoot,
                bundleName: bundleName,
                executableName: executableName,
            ) else { continue }

            guard Self.isTrustedExecutable(at: resolvedInstalledClientPath, trustedOwner: trustedOwner, followSymlinks: false),
                  Self.isTrustedExecutable(at: resolvedClientPath, trustedOwner: trustedOwner, followSymlinks: false)
            else { return false }

            if verifyMirror(installedBundlePath: installedBundlePath, containerBundlePath: containerBundlePath) {
                return true
            }
        }
        return false
    }

    /// Performs whole-bundle exact mirror verification between `installedBundlePath` and `containerBundlePath`.
    public func verifyMirror(installedBundlePath: String, containerBundlePath: String) -> Bool {
        guard Self.isCleanAbsolutePath(installedBundlePath, allowTrailingSlash: true),
              Self.isCleanAbsolutePath(containerBundlePath, allowTrailingSlash: true) else { return false }

        let trimmedInstalled = Self.trimTrailingSlash(installedBundlePath)
        let trimmedContainer = Self.trimTrailingSlash(containerBundlePath)

        var rawInstalledStat = stat()
        var rawContainerStat = stat()
        guard lstat(trimmedInstalled, &rawInstalledStat) == 0,
              rawInstalledStat.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              lstat(trimmedContainer, &rawContainerStat) == 0,
              rawContainerStat.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              let installedRoot = try? FilaPath.resolve(trimmedInstalled),
              let containerRoot = try? FilaPath.resolve(trimmedContainer) else { return false }

        let cacheKey = CacheKey(installedBundlePath: installedRoot, containerBundlePath: containerRoot)

        let installedRootFd = Darwin.open(installedRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard installedRootFd >= 0 else {
            invalidate(cacheKey)
            return false
        }
        defer { close(installedRootFd) }

        let containerRootFd = Darwin.open(containerRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard containerRootFd >= 0 else {
            invalidate(cacheKey)
            return false
        }
        defer { close(containerRootFd) }

        guard let installedSnapshot = snapshotBundle(rootFd: installedRootFd),
              let containerSnapshot = snapshotBundle(rootFd: containerRootFd),
              Self.treesStructurallyMatch(installedSnapshot, containerSnapshot)
        else {
            invalidate(cacheKey)
            return false
        }

        let currentPair = CachedSnapshot(installed: installedSnapshot, container: containerSnapshot)
        if checkCacheHit(for: cacheKey, matching: currentPair) {
            return true
        }

        var readBuffer = [UInt8](repeating: 0, count: Self.hashChunkByteCount)
        var hashedThisPass = 0

        for (installedEntry, containerEntry) in zip(installedSnapshot.entries, containerSnapshot.entries) {
            guard installedEntry.kind == .regularFile else { continue }
            guard let installedDigest = hashRegularFile(
                      rootFd: installedRootFd,
                      entry: installedEntry,
                      buffer: &readBuffer,
                  ),
                  let containerDigest = hashRegularFile(
                      rootFd: containerRootFd,
                      entry: containerEntry,
                      buffer: &readBuffer,
                  ),
                  installedDigest == containerDigest
            else {
                invalidate(cacheKey)
                return false
            }
            hashedThisPass += 1
        }

        storeCache(currentPair, for: cacheKey, hashedFiles: hashedThisPass)
        return true
    }

    // MARK: - Shared Path & Ownership Helpers

    /// Returns `true` when `path` is owned by `trustedOwner`, is a regular user-executable file,
    /// and is neither group- nor world-writable.
    public static func isTrustedExecutable(at path: String, trustedOwner: uid_t = 0, followSymlinks: Bool = true) -> Bool {
        var metadata = stat()
        let result = followSymlinks ? stat(path, &metadata) : lstat(path, &metadata)
        guard result == 0 else { return false }
        return metadata.st_uid == trustedOwner
            && metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
            && metadata.st_mode & mode_t(S_IXUSR) != 0
            && metadata.st_mode & mode_t(S_IWGRP | S_IWOTH) == 0
    }

    /// Validates that `bundlePath` is a real directory strictly at `<containerAppsRoot>/<UUID>/<bundleName>`.
    public static func isContainerBundlePath(
        _ bundlePath: String,
        containerAppsRoot: String = defaultContainerAppsRoot,
        bundleName: String,
    ) -> Bool {
        guard isCleanAbsolutePath(bundlePath, allowTrailingSlash: true) else { return false }
        let trimmedRaw = trimTrailingSlash(bundlePath)

        var rawStat = stat()
        guard lstat(trimmedRaw, &rawStat) == 0,
              rawStat.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return false }

        let rawBundleName = FilaPath.name(of: trimmedRaw)
        let rawUUID = FilaPath.name(of: FilaPath.directory(of: trimmedRaw))
        guard rawBundleName == bundleName, isRFC4122UUID(rawUUID),
              let resolvedRoot = try? FilaPath.resolve(containerAppsRoot),
              let resolvedBundle = try? FilaPath.resolve(trimmedRaw) else { return false }

        let expected = resolvedRoot + "/" + rawUUID + "/" + bundleName
        return resolvedBundle == expected
    }

    /// Strict 36-character RFC 4122 UUID check (8-4-4-4-12 ASCII hex, no path separators).
    public static func isRFC4122UUID(_ component: String) -> Bool {
        let bytes = Array(component.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                guard isASCIIHexDigit(byte) else { return false }
            }
        }
        return true
    }

    // MARK: - Private Path Matching

    private static func matchedContainerBundlePath(
        rawExecutablePath: String,
        resolvedExecutablePath: String,
        resolvedContainerAppsRoot: String,
        bundleName: String,
        executableName: String,
    ) -> String? {
        let rawExecName = FilaPath.name(of: rawExecutablePath)
        let rawBundleDir = FilaPath.directory(of: rawExecutablePath)
        let rawBundleName = FilaPath.name(of: rawBundleDir)
        let rawUUID = FilaPath.name(of: FilaPath.directory(of: rawBundleDir))

        guard rawExecName == executableName,
              rawBundleName == bundleName,
              isRFC4122UUID(rawUUID) else { return nil }

        let expectedBundle = resolvedContainerAppsRoot + "/" + rawUUID + "/" + bundleName
        let expectedExecutable = expectedBundle + "/" + executableName
        guard resolvedExecutablePath == expectedExecutable else { return nil }
        return expectedBundle
    }

    private static func isCleanAbsolutePath(_ path: String, allowTrailingSlash: Bool) -> Bool {
        guard path.utf8.first == UInt8(ascii: "/"), !path.utf8.contains(0) else { return false }
        let normalized = allowTrailingSlash ? trimTrailingSlash(path) : path
        guard normalized.count > 1 else { return false }
        let remainder = normalized.dropFirst()
        for component in remainder.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." || component == ".." {
                return false
            }
        }
        return true
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        if path.count > 1, path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    private static func isASCIIHexDigit(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "F"))
    }

    // MARK: - Tree Snapshot & Validation

    private func snapshotBundle(rootFd: Int32) -> BundleTreeSnapshot? {
        var rootStat = stat()
        guard fstat(rootFd, &rootStat) == 0,
              rootStat.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              isTrustedMetadata(rootStat) else { return nil }

        var entries: [EntrySnapshot] = []
        guard walkDirectory(dirFd: rootFd, relativePrefix: "", depth: 0, entries: &entries) else {
            return nil
        }

        entries.sort { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
        guard Self.validateSymlinks(in: entries) else { return nil }
        return BundleTreeSnapshot(root: DirectoryMetadata(stat: rootStat), entries: entries)
    }

    private func walkDirectory(
        dirFd: Int32,
        relativePrefix: String,
        depth: Int,
        entries: inout [EntrySnapshot],
    ) -> Bool {
        guard depth <= Self.maxDirectoryDepth else { return false }

        let dupFd = dup(dirFd)
        guard dupFd >= 0 else { return false }
        guard let dir = fdopendir(dupFd) else {
            close(dupFd)
            return false
        }
        defer { closedir(dir) }

        while true {
            Darwin.errno = 0
            guard let record = readdir(dir) else {
                return Darwin.errno == 0
            }
            let rawName = filaEntryName(record)
            let name = String(cString: rawName)
            if name == "." || name == ".." { continue }
            guard !name.isEmpty, !name.utf8.contains(UInt8(ascii: "/")) else { return false }

            var info = stat()
            guard fstatat(dirFd, rawName, &info, AT_SYMLINK_NOFOLLOW) == 0, isTrustedMetadata(info) else { return false }

            let relativePath = relativePrefix.isEmpty ? name : relativePrefix + "/" + name
            switch info.st_mode & mode_t(S_IFMT) {
            case mode_t(S_IFDIR):
                entries.append(EntrySnapshot(relativePath: relativePath, kind: .directory, stat: info))
                let childFd = openat(dirFd, rawName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childFd >= 0 else { return false }
                defer { close(childFd) }
                var childStat = stat()
                guard fstat(childFd, &childStat) == 0,
                      childStat.st_dev == info.st_dev,
                      childStat.st_ino == info.st_ino,
                      childStat.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                      isTrustedMetadata(childStat),
                      walkDirectory(dirFd: childFd, relativePrefix: relativePath, depth: depth + 1, entries: &entries)
                else {
                    return false
                }

            case mode_t(S_IFREG):
                entries.append(EntrySnapshot(relativePath: relativePath, kind: .regularFile, stat: info))

            case mode_t(S_IFLNK):
                guard let target = readLinkTarget(dirFd: dirFd, name: rawName),
                      !target.isEmpty,
                      !target.hasPrefix("/") else { return false }
                entries.append(EntrySnapshot(relativePath: relativePath, kind: .symlink(target: target), stat: info))

            default:
                // Reject FIFOs, sockets, block/char devices, whiteouts, and any other special node.
                return false
            }
        }
    }

    private func isTrustedMetadata(_ info: stat) -> Bool {
        info.st_uid == trustedOwner && info.st_mode & mode_t(S_IWGRP | S_IWOTH) == 0
    }

    private func readLinkTarget(dirFd: Int32, name: UnsafePointer<CChar>) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 1)
        let length = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return -1 }
            return readlinkat(dirFd, name, base, raw.count)
        }
        guard length > 0, length < buffer.count else { return nil }
        let slice = buffer[..<length]
        guard !slice.contains(0) else { return nil }
        return String(bytes: slice, encoding: .utf8)
    }

    private static func validateSymlinks(in entries: [EntrySnapshot]) -> Bool {
        var symlinks: [String: String] = [:]
        for entry in entries {
            if case let .symlink(target) = entry.kind {
                symlinks[entry.relativePath] = target
            }
        }
        guard !symlinks.isEmpty else { return true }

        for (relativePath, target) in symlinks {
            if target.isEmpty || target.hasPrefix("/") { return false }

            let parentPath = relativePath.contains("/") ? FilaPath.directory(of: relativePath) : ""
            var currentComponents: [Substring] = parentPath.isEmpty ? [] : parentPath.split(separator: "/")
            var pending: [Substring] = target.split(separator: "/", omittingEmptySubsequences: false)
            var hops = 0

            while !pending.isEmpty {
                let component = pending.removeFirst()
                if component.isEmpty || component == "." { continue }
                if component == ".." {
                    guard !currentComponents.isEmpty else { return false }
                    currentComponents.removeLast()
                    continue
                }
                currentComponents.append(component)
                let candidate = currentComponents.joined(separator: "/")
                if let chainedTarget = symlinks[candidate] {
                    hops += 1
                    guard hops <= maxSymlinkHops, !chainedTarget.isEmpty, !chainedTarget.hasPrefix("/") else { return false }
                    currentComponents.removeLast()
                    let nextComponents = chainedTarget.split(separator: "/", omittingEmptySubsequences: false)
                    pending.insert(contentsOf: nextComponents, at: 0)
                }
            }
        }
        return true
    }

    private static func treesStructurallyMatch(_ a: BundleTreeSnapshot, _ b: BundleTreeSnapshot) -> Bool {
        guard a.entries.count == b.entries.count else { return false }
        for (lhs, rhs) in zip(a.entries, b.entries) {
            guard lhs.relativePath == rhs.relativePath, lhs.kind == rhs.kind else { return false }
            if lhs.kind == .regularFile, lhs.size != rhs.size { return false }
        }
        return true
    }

    // MARK: - Streaming SHA-256

    private func hashRegularFile(
        rootFd: Int32,
        entry: EntrySnapshot,
        buffer: inout [UInt8],
    ) -> [UInt8]? {
        let fd = entry.relativePath.withCString { path in
            openat(rootFd, path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              isTrustedMetadata(info),
              info.st_dev == entry.device,
              info.st_ino == entry.inode,
              info.st_size == entry.size,
              info.st_mtimespec.tv_sec == entry.mtimeSeconds,
              info.st_mtimespec.tv_nsec == entry.mtimeNanoseconds
        else { return nil }

        var context = CC_SHA256_CTX()
        CC_SHA256_Init(&context)

        var totalBytesRead: off_t = 0
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if bytesRead < 0 {
                if Darwin.errno == EINTR { continue }
                return nil
            }
            if bytesRead == 0 { break }
            totalBytesRead += off_t(bytesRead)
            guard totalBytesRead <= entry.size else { return nil }
            buffer.withUnsafeBytes { raw in
                _ = CC_SHA256_Update(&context, raw.baseAddress, CC_LONG(bytesRead))
            }
        }

        guard totalBytesRead == entry.size else { return nil }

        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = CC_SHA256_Final(&digest, &context)
        return digest
    }

    // MARK: - Thread-Safe Cache

    private func checkCacheHit(for key: CacheKey, matching pair: CachedSnapshot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard cache[key] == pair else { return false }
        _cacheHitCount += 1
        return true
    }

    private func storeCache(_ pair: CachedSnapshot, for key: CacheKey, hashedFiles: Int) {
        lock.lock()
        defer { lock.unlock() }
        if cache.count >= Self.maxCacheEntries, cache[key] == nil {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = pair
        _hashedFileCount += hashedFiles
    }

    private func invalidate(_ key: CacheKey) {
        lock.lock()
        defer { lock.unlock() }
        cache.removeValue(forKey: key)
    }
}
