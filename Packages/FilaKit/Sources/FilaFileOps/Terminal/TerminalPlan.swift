import Darwin
import FilaProtocol
import Foundation

struct TerminalPlan {
    var executable: String
    var targetExecutable: String
    var arguments: [String]
    var environment: [String: String]
    var workingDirectory: String?
    /// Non-nil only when dropping credentials; nil leaves the current process identity untouched.
    var credential: Credential?

    struct Credential {
        var uid: uid_t
        var gid: gid_t
    }

    private static let bootstrapShells = ["/bin/zsh", "/bin/bash", "/bin/sh"]
    private static let packageInstaller = "/usr/bin/dpkg"
    private static let bootstrapBinaryDirectories = ["/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin"]
    private static let systemBinaryDirectories = ["/usr/sbin", "/usr/bin", "/sbin", "/bin"]

    init(request: TerminalRequest, layout: BootstrapLayout) throws {
        let session = try Self.sessionUser(request.user, layout: layout)
        let user = session.entry
        credential = session.credential
        var environment = Self.baseEnvironment(user: user, layout: layout)
        var inputIsRootControlled = true

        if let package = request.package {
            guard request.executable == nil, request.user == .root else {
                throw FilaFailure(code: .invalidRequest, path: package)
            }
            let resolved = try FilaPath.resolve(package)
            var info = stat()
            guard stat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw FilaFailure(code: .notFound, systemError: ENOENT, path: package)
            }
            let dpkg = layout.resolve(layout.bootstrapPath(Self.packageInstaller))
            guard Self.isExecutableFile(dpkg) else {
                throw FilaFailure(code: .notFound, systemError: ENOENT, path: dpkg)
            }
            executable = dpkg
            arguments = [dpkg, "-i", layout.systemPath(resolved)]
        } else if let requested = request.executable {
            let resolved = try FilaPath.resolve(requested)
            guard Self.isExecutableFile(resolved) else {
                throw FilaFailure(code: .notPermitted, systemError: EACCES, path: requested)
            }
            inputIsRootControlled = Self.isRootControlled(resolved)
            if request.redirectsScriptInterpreter, let named = Self.shebangInterpreter(of: resolved) {
                guard let interpreter = Self.program(named: named, layout: layout) else {
                    throw FilaFailure(code: .notFound, systemError: ENOENT, path: named)
                }
                executable = interpreter
                arguments = [interpreter, layout.systemPath(resolved)]
            } else {
                executable = resolved
                arguments = [resolved]
            }
        } else {
            executable = ""
            arguments = []
        }

        targetExecutable = arguments.isEmpty ? "" : try FilaPath.resolve(executable)
        if !arguments.isEmpty {
            executable = targetExecutable
            arguments[0] = targetExecutable
        }
        // Only run shell startup files before root exec when every path component is root-controlled.
        let initializesTarget = getuid() != 0 || credential != nil || request.executable == nil
            || (inputIsRootControlled && Self.isRootControlled(targetExecutable))

        if let shell = Self.loginShell(user: user, layout: layout) {
            environment["SHELL"] = shell
            let shellPath = try FilaPath.resolve(layout.resolve(shell))
            guard Self.isExecutableFile(shellPath) else {
                throw FilaFailure(code: .notPermitted, systemError: EACCES, path: shellPath)
            }
            if arguments.isEmpty {
                executable = shellPath
                targetExecutable = shellPath
                arguments = [shellPath] + (Self.shellExecArguments(shell) == nil ? [] : ["-il"])
            } else if initializesTarget, let invocation = Self.shellExecArguments(shell) {
                arguments[0] = layout.programPath(executable)
                arguments = [shellPath] + invocation + arguments
                executable = shellPath
            }
        } else if arguments.isEmpty {
            throw FilaFailure(code: .notFound, systemError: ENOENT)
        }

        self.environment = environment
        workingDirectory = Self.firstDirectory([request.workingDirectory, user.map { layout.resolve($0.home) }, user?.home])
    }

    private static func sessionUser(
        _ requested: TerminalUser,
        layout: BootstrapLayout,
    ) throws -> (entry: PasswdEntry?, credential: Credential?) {
        guard requested == .mobile, getuid() == 0 else {
            return (PasswdEntry.current(layout: layout), nil)
        }
        guard let mobile = PasswdEntry.named(TerminalUser.mobileName, layout: layout) else {
            throw FilaFailure(code: .notFound, systemError: ENOENT)
        }
        return (mobile, Credential(uid: mobile.uid, gid: mobile.gid))
    }

    private static func baseEnvironment(user: PasswdEntry?, layout: BootstrapLayout) -> [String: String] {
        var environment = [
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "TERM_PROGRAM": "Fila",
            "LC_TERMINAL": "Fila",
            // LC_CTYPE only: iOS lacks full locale categories, so LANG/LC_ALL falls back to C.
            "LC_CTYPE": preferredLocale,
            "PATH": path(layout: layout),
        ]
        if let user {
            environment["HOME"] = user.home
            environment["USER"] = user.name
            environment["LOGNAME"] = user.name
        }
        return environment
    }

    private static func path(layout: BootstrapLayout) -> String {
        var directories: [String] = []
        let candidates = bootstrapBinaryDirectories.map(layout.bootstrapPath) + systemBinaryDirectories.map(layout.systemPath)
        for directory in candidates where !directories.contains(directory) { directories.append(directory) }
        return directories.joined(separator: ":")
    }

    private static let preferredLocale: String = ["en_US.UTF-8", "UTF-8"].first {
        var info = stat()
        return stat("/usr/share/locale/\($0)/LC_CTYPE", &info) == 0
    } ?? "UTF-8"

    private static func loginShell(user: PasswdEntry?, layout: BootstrapLayout) -> String? {
        let usable: (String) -> Bool = { candidate in
            guard let resolved = try? FilaPath.resolve(layout.resolve(candidate)) else { return false }
            return Self.isExecutableFile(resolved)
        }
        if let named = user?.shell, named.hasPrefix("/"), !named.utf8.contains(0),
           let shell = [named, layout.bootstrapPath(named)].first(where: usable)
        {
            return shell
        }
        return bootstrapShells.map(layout.bootstrapPath).first(where: usable)
    }

    private static func shellExecArguments(_ shell: String) -> [String]? {
        switch FilaPath.name(of: shell) {
        case "sh", "dash", "bash", "zsh", "ksh": ["-ilc", #"exec "$@""#, "fila-exec"]
        case "fish": ["-ilc", "exec $argv"]
        default: nil
        }
    }

    static func isRootControlled(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var component = path
        while true {
            var info = stat()
            guard lstat(component, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
                  info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR else { return false }
            if let acl = acl_get_file(component, ACL_TYPE_EXTENDED) {
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                var entry: acl_entry_t?
                if acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0 { return false }
                guard errno == EINVAL else { return false }
            } else if errno != ENOTSUP, errno != ENOENT {
                return false
            }
            if component == "/" { return true }
            component = (component as NSString).deletingLastPathComponent
        }
    }

    private static let shebangLimit = 512

    /// Reads an interpreter from a `#!` line only when no extra flags/arguments are present (except `env <prog>`).
    static func shebangInterpreter(of path: String) -> String? {
        // O_NONBLOCK prevents a swapped FIFO from blocking the daemon's control queue.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG else { return nil }
        var buffer = [UInt8](repeating: 0, count: shebangLimit)
        var filled = 0
        while filled < shebangLimit {
            let got = buffer.withUnsafeMutableBytes {
                read(descriptor, $0.baseAddress?.advanced(by: filled), shebangLimit - filled)
            }
            if got > 0 { filled += got; continue }
            if got < 0, Darwin.errno == EINTR { continue }
            break
        }
        guard filled > 2, buffer[0] == UInt8(ascii: "#"), buffer[1] == UInt8(ascii: "!") else { return nil }
        let line = buffer[2 ..< filled].prefix { $0 != UInt8(ascii: "\n") && $0 != 0 }
        let fields = String(decoding: line, as: UTF8.self)
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
            .map(String.init)
        guard let first = fields.first else { return nil }
        guard first.split(separator: "/").last == "env" else { return fields.count == 1 ? first : nil }
        guard fields.count == 2, let named = fields.last, !named.hasPrefix("-"), !named.contains("=") else { return nil }
        return named
    }

    private static func program(named name: String, layout: BootstrapLayout) -> String? {
        if name.hasPrefix("/") {
            for candidate in [name, layout.bootstrapPath(name), layout.systemPath(name)] {
                let real = layout.resolve(candidate)
                if isExecutableFile(real) { return real }
            }
            return nil
        }
        guard !name.isEmpty, !name.utf8.contains(UInt8(ascii: "/")) else { return nil }
        let directories = bootstrapBinaryDirectories.map(layout.bootstrapPath) + systemBinaryDirectories.map(layout.systemPath)
        for directory in directories {
            let real = layout.resolve(directory + "/" + name)
            if isExecutableFile(real) { return real }
        }
        return nil
    }

    static func isExecutableFile(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return access(path, X_OK) == 0
    }

    private static func firstDirectory(_ candidates: [String?]) -> String? {
        for case let path? in candidates {
            var info = stat()
            if stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { return path }
        }
        return nil
    }
}
