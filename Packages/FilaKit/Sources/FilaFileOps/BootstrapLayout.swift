import Darwin

public struct BootstrapLayout {
    enum Kind: Equatable {
        case none
        case rootless(prefix: String)
        case roothide(jbroot: String)
    }

    public static let rootlessPrefix = "/var/jb"
    let kind: Kind

    init(kind: Kind) { self.kind = kind }

    init(installRoot: String) {
        var isBootstrap: Bool {
            var info = stat()
            return stat(installRoot + "/usr/libexec", &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        }
        if installRoot.isEmpty {
            kind = .none
        } else if (try? FilaPath.resolve(Self.rootlessPrefix)) == installRoot {
            // Keep the compiled-in literal prefix even when `/var/jb` symlinks to a randomized path.
            kind = .rootless(prefix: Self.rootlessPrefix)
        } else {
            kind = isBootstrap ? .roothide(jbroot: installRoot) : .none
        }
    }

    func bootstrapPath(_ path: String) -> String {
        switch kind {
        case .none, .roothide: path
        case let .rootless(prefix): prefix + path
        }
    }

    func systemPath(_ path: String) -> String {
        switch kind {
        case .none, .rootless: path
        case .roothide: "/rootfs" + path
        }
    }

    func resolve(_ path: String) -> String {
        switch kind {
        case .none, .rootless: path
        case let .roothide(jbroot): path.hasPrefix("/") ? jbroot + path : path
        }
    }

    func programPath(_ path: String) -> String {
        guard case let .roothide(root) = kind else { return path }
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count)) : systemPath(path)
    }
}
