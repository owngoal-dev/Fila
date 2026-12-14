import Foundation

public enum FilaGuard {
    public static func protectedRoots(bootstrapRoot: String) -> [String] {
        var roots = [
            "/", "/Applications", "/Library", "/System", "/bin", "/cores", "/dev", "/opt",
            "/private", "/private/etc", "/private/preboot", "/private/tmp",
            "/private/var", "/private/var/containers", "/private/var/db",
            "/private/var/mobile", "/private/var/mobile/Containers", "/private/var/mobile/Library",
            "/private/var/root", "/sbin", "/usr",
            // macOS host-harness roots.
            "/Network", "/System/Volumes", "/Users", "/Volumes",
        ]
        let root = normalize(bootstrapRoot)
        if root != "/" {
            roots.append(root)
            roots.append(contentsOf: ["/Applications", "/Library", "/usr", "/var", "/etc"].map { root + $0 })
        }
        return roots
    }

    /// Pass a `realpath(3)`-resolved path; lexical `normalize` is defense in depth.
    public static func isDestructionProtected(_ path: String, bootstrapRoot: String) -> Bool {
        let target = normalize(path)
        return protectedRoots(bootstrapRoot: bootstrapRoot).contains { root in
            let root = normalize(root)
            return target == root || isAncestor(target, of: root)
        }
    }

    public static func isAncestor(_ ancestor: String, of path: String) -> Bool {
        let ancestor = components(of: ancestor)
        let path = components(of: path)
        return path.count > ancestor.count && path.starts(with: ancestor)
    }

    public static func normalize(_ path: String) -> String {
        "/" + components(of: path).joined(separator: "/")
    }

    /// Byte-level check matching kernel splitting: `"/" + "\u{301}"` is one `Character` but still splits in POSIX.
    public static func isComponent(_ name: String) -> Bool {
        let bytes = name.utf8
        return !bytes.isEmpty && !bytes.contains(UInt8(ascii: "/")) && !bytes.contains(0)
            && !bytes.elementsEqual(".".utf8) && !bytes.elementsEqual("..".utf8)
    }

    private static func components(of path: String) -> [String] {
        var components: [String] = []
        for bytes in path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true) {
            let component = String(decoding: bytes, as: UTF8.self)
            switch component {
            case ".": continue
            case "..": if !components.isEmpty { components.removeLast() }
            default: components.append(component)
            }
        }
        return components
    }
}
