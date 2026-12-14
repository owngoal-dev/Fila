import FilaProtocol
import Foundation

public enum RemotePath {
    public static func filesystemPath(for target: String, root: String) -> String? {
        guard let components = components(of: target) else { return nil }
        let base = root == "/" ? "" : root
        return components.isEmpty ? (base.isEmpty ? "/" : base) : base + "/" + components.joined(separator: "/")
    }

    // Split on raw UTF-8 '/' before percent-decoding so %2F / combining marks cannot traverse parents.
    static func components(of target: String) -> [String]? {
        let slash = UInt8(ascii: "/")
        var text = Array(target.utf8)
        if let cut = text.firstIndex(where: { $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#") }) {
            text.removeSubrange(cut...)
        }
        if text.first != slash, let scheme = index(of: Array("://".utf8), in: text) {
            let rest = text[(scheme + 3)...]
            guard let start = rest.firstIndex(of: slash) else { return [] }
            text = Array(rest[start...])
        }
        guard text.first == slash else { return nil }
        var result: [String] = []
        for raw in text.split(separator: slash, omittingEmptySubsequences: true) {
            guard let name = String(decoding: raw, as: UTF8.self).removingPercentEncoding,
                  FilaGuard.isComponent(name) else { return nil }
            result.append(name)
        }
        return result
    }

    private static func index(of pattern: [UInt8], in bytes: [UInt8]) -> Int? {
        guard bytes.count >= pattern.count else { return nil }
        return (0 ... bytes.count - pattern.count).first { bytes[$0 ..< $0 + pattern.count].elementsEqual(pattern) }
    }

    public static func href(for path: String, root: String, isCollection: Bool) -> String {
        let base = root == "/" ? "" : root
        var remainder = path.utf8[...]
        if !base.isEmpty, remainder.starts(with: base.utf8) { remainder = remainder.dropFirst(base.utf8.count) }
        let encoded = remainder.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true)
            .map { escape(String(decoding: $0, as: UTF8.self)) }
            .joined(separator: "/")
        let href = "/" + encoded
        return isCollection && href != "/" ? href + "/" : href
    }

    static func escape(_ component: some StringProtocol) -> String {
        var out = ""
        for byte in component.utf8 {
            switch byte {
            case UInt8(ascii: "A") ... UInt8(ascii: "Z"),
                 UInt8(ascii: "a") ... UInt8(ascii: "z"),
                 UInt8(ascii: "0") ... UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "~"):
                out.append(Character(UnicodeScalar(byte)))
            default:
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    public static func join(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/" + name : directory + "/" + name
    }

    public static func parent(of path: String) -> String { (path as NSString).deletingLastPathComponent }
    public static func name(of path: String) -> String { (path as NSString).lastPathComponent }
}
