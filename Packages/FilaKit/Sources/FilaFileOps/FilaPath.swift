import Darwin
import FilaProtocol
import Foundation

public enum FilaPath {
    private static let slash = UInt8(ascii: "/")

    /// Resolves parent via `realpath(3)` and keeps the final component unresolved for no-follow operations.
    public static func canonical(_ path: String) throws -> String {
        guard path.utf8.first == slash, !path.utf8.contains(0) else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: path)
        }
        var trimmed = path.utf8[...]
        while trimmed.count > 1, trimmed.last == slash { trimmed.removeLast() }
        guard trimmed.count > 1 else { return "/" }
        let whole = String(decoding: trimmed, as: UTF8.self)
        let leaf = name(of: whole)
        guard leaf != ".", leaf != ".." else { return try resolve(whole) }
        return try join(resolve(directory(of: whole)), leaf)
    }

    public static func resolve(_ path: String) throws -> String {
        guard !path.utf8.contains(0) else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: path)
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let resolved = path.withCString { source in
            buffer.withUnsafeMutableBufferPointer { realpath(source, $0.baseAddress) }
        }
        guard resolved != nil else { throw FilaFailure(errno: Darwin.errno, path: path) }
        return String(cString: buffer)
    }

    public static func directory(of path: String) -> String {
        let bytes = path.utf8
        guard let separator = bytes.lastIndex(of: slash), separator != bytes.startIndex else { return "/" }
        return String(decoding: bytes[..<separator], as: UTF8.self)
    }

    public static func name(of path: String) -> String {
        let bytes = path.utf8
        guard path != "/", let separator = bytes.lastIndex(of: slash) else { return path }
        return String(decoding: bytes[bytes.index(after: separator)...], as: UTF8.self)
    }

    public static func join(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/" + name : directory + "/" + name
    }
}

public func filaExists(_ path: String) -> Bool {
    var metadata = stat()
    return lstat(path, &metadata) == 0
}
