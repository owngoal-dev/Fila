import CRemoveFile
import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation

final class Scratch {
    let root: String
    private var mounts: [String] = []

    init(_ label: String = "tests", parent: String = "/private/tmp") {
        let created = "\(parent)/fila-tests-\(label)-\(getpid())-\(UInt32.random(in: 0 ..< .max))"
        precondition(mkdir(created, 0o755) == 0, "scratch directory: \(String(cString: strerror(errno)))")
        // /private/tmp is root:wheel; chown to current gid so cross-volume copies succeed.
        _ = chown(created, getuid(), getgid())
        root = (try? FilaPath.resolve(created)) ?? created
    }

    deinit {
        for mount in mounts.reversed() { huntDetach(mount) }
        huntUnlock(root)
        removefile(root, nil, removefile_flags_t(REMOVEFILE_RECURSIVE))
    }

    func path(_ relative: String) -> String { root + "/" + relative }

    @discardableResult
    func directory(_ relative: String, mode: mode_t = 0o755) -> String {
        var built = root
        // Split on UTF-8 bytes so "/" + combining mark doesn't merge into one Character.
        for component in relative.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true) {
            built += "/" + String(decoding: component, as: UTF8.self)
            precondition(mkdir(built, mode) == 0 || errno == EEXIST, "mkdir \(built): \(String(cString: strerror(errno)))")
        }
        return built
    }

    @discardableResult
    func file(_ relative: String, bytes: [UInt8], mode: mode_t = 0o644) -> String {
        let path = path(relative)
        let fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, mode)
        precondition(fd >= 0, "open \(path): \(String(cString: strerror(errno)))")
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        return path
    }

    @discardableResult
    func file(_ relative: String, contents: String = "fila", mode: mode_t = 0o644) -> String {
        file(relative, bytes: Array(contents.utf8), mode: mode)
    }

    @discardableResult
    func file(_ relative: String, _ text: String, mode: mode_t = 0o644) -> String {
        file(relative, bytes: Array(text.utf8), mode: mode)
    }

    @discardableResult
    func link(_ relative: String, to target: String) -> String {
        let path = path(relative)
        precondition(symlink(target, path) == 0, "symlink \(path)")
        return path
    }

    func mountVolume(_ name: String, megabytes: Int) -> String? {
        let image = path(name + ".sparseimage")
        let mountPoint = directory(name + "-mnt")
        guard huntRun("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(megabytes)m", "-fs", "APFS", "-type", "SPARSE", "-volname", "FilaTests\(name)", path(name)]) == 0,
              huntRun("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-noautoopen", "-owners", "on", "-mountpoint", mountPoint, image]) == 0
        else { return nil }
        mounts.append(mountPoint)
        return (try? FilaPath.resolve(mountPoint)) ?? mountPoint
    }
}

typealias HuntScratch = Scratch

func metadata(of path: String) -> stat? {
    var found = stat()
    return lstat(path, &found) == 0 ? found : nil
}

func exists(_ path: String) -> Bool { metadata(of: path) != nil }

func permissions(of path: String) -> mode_t? { metadata(of: path).map { $0.st_mode & 0o7777 } }

func hasFlag(_ flag: Int32, at path: String) -> Bool { (metadata(of: path)?.st_flags ?? 0) & UInt32(flag) != 0 }

func setExtendedAttribute(_ name: String, to value: String, at path: String) {
    let written = value.withCString { setxattr(path, name, $0, strlen($0), 0, XATTR_NOFOLLOW) }
    precondition(written == 0, "setxattr \(path): \(String(cString: strerror(errno)))")
}

func extendedAttribute(_ name: String, at path: String) -> String? {
    let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
    guard size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size + 1)
    let read = buffer.withUnsafeMutableBufferPointer { getxattr(path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
    return read > 0 ? String(cString: buffer) : nil
}
