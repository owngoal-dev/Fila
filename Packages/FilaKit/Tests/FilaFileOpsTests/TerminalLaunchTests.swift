import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import FilaTestSupport
import Foundation
import Testing

@Suite("Terminal")
struct TerminalLaunchTests {
    private let account = Scratch()

    init() {
        account.directory("etc")
        account.file("etc/passwd", contents: "tester:*:\(getuid()):\(getgid()):Tester:\(account.root):/bin/sh\n")
    }

    private func openTerminal(_ request: TerminalRequest) throws -> TerminalLaunch {
        let plan = try TerminalPlan(request: request, layout: BootstrapLayout(kind: .rootless(prefix: account.root)))
        return try TerminalSpawn.run(plan, sessionHolder: TerminalSessionFixture.executable, columns: request.columns, rows: request.rows)
    }

    private func end(_ launch: TerminalLaunch) {
        close(launch.descriptor)
        let ended = DispatchSemaphore(value: 0)
        launch.process.watch { ended.signal() }
        launch.process.terminate()
        #expect(ended.wait(timeout: .now() + 10) == .success)
    }

    private func send(_ text: String, to descriptor: Int32) -> Int {
        text.withCString { write(descriptor, $0, strlen($0)) }
    }

    private func disableEcho(_ descriptor: Int32) throws {
        var attributes = termios()
        try #require(tcgetattr(descriptor, &attributes) == 0)
        attributes.c_lflag &= ~tcflag_t(ECHO)
        try #require(tcsetattr(descriptor, TCSANOW, &attributes) == 0)
    }

    private func readUntil(_ descriptor: Int32, contains needle: String, seconds: Double = 5) -> String {
        var collected = "", buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let got = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, 4096) }
            if got > 0 {
                collected += String(decoding: buffer[0 ..< got], as: UTF8.self)
                if collected.contains(needle) { return collected }
            } else if got < 0, errno == EINTR || errno == EAGAIN {
                continue
            } else {
                break
            }
        }
        return collected
    }

    @Test
    func `launch confirmation distinguishes EOF, errno, and damaged reports`() throws {
        var failure: Int32 = ENOEXEC
        let full = withUnsafeBytes(of: &failure) { Data($0) }
        for payload in [Data(), Data(repeating: 0, count: 4), full, Data(full.prefix(2))] {
            var descriptors: [Int32] = [-1, -1]
            try #require(pipe(&descriptors) == 0)
            defer { close(descriptors[0]) }
            let sent = payload.withUnsafeBytes { Darwin.write(descriptors[1], $0.baseAddress, $0.count) }
            close(descriptors[1])
            try #require(sent == payload.count)
            if payload.count == 4 {
                #expect(try TerminalSpawn.readReport(descriptors[0]) == (payload == full ? ENOEXEC : nil))
            } else {
                #expect(throws: FilaFailure.self) { try TerminalSpawn.readReport(descriptors[0]) }
            }
        }
        let reportFailure = #expect(throws: FilaFailure.self) { try TerminalSpawn.readReport(-1) }
        #expect(reportFailure?.systemError == EBADF)
    }

    @Test
    func `Login initialization admits root-controlled targets and rejects user-writable paths`() {
        #expect(TerminalPlan.isRootControlled("/bin/echo"))
        let scratch = Scratch()
        #expect(!TerminalPlan.isRootControlled(scratch.file("program", mode: 0o700)))
        #expect(!TerminalPlan.isRootControlled(scratch.root + "/missing"))
        #expect(!TerminalPlan.isRootControlled("relative"))
    }

    @Test
    func `An account shell symlink is canonicalized before launch`() throws {
        let scratch = Scratch()
        scratch.directory("etc")
        let shell = scratch.link("sh", to: "/bin/sh")
        scratch.file("etc/passwd", contents: "tester:*:\(getuid()):\(getgid()):Tester:/:\(shell)\n")
        let plan = try TerminalPlan(request: TerminalRequest(), layout: BootstrapLayout(kind: .rootless(prefix: scratch.root)))
        #expect(plan.executable == "/bin/sh" && plan.targetExecutable == "/bin/sh")
    }

    @Test
    func `a child reports an executable format refusal instead of a successful launch`() throws {
        let scratch = Scratch()
        let file = scratch.file("invalid-program", contents: "Fila format fixture\n", mode: 0o700)
        let failure = #expect(throws: FilaFailure.self) {
            let plan = try TerminalPlan(request: TerminalRequest(executable: file), layout: BootstrapLayout(kind: .roothide(jbroot: scratch.root)))
            return try TerminalSpawn.run(plan, sessionHolder: TerminalSessionFixture.executable, columns: 80, rows: 24)
        }
        #expect(failure?.systemError == ENOEXEC)
    }

    @Test
    func `a program runs, and a child that exits at once is still reaped`() throws {
        let scratch = Scratch()
        let launch = try openTerminal(TerminalRequest(executable: scratch.link("echo", to: "/bin/echo")))
        defer { close(launch.descriptor) }
        #expect(launch.executable == "/bin/echo" && launch.launcher == "/bin/sh" && launch.userIdentifier == getuid())
        let ended = DispatchSemaphore(value: 0)
        launch.process.watch { ended.signal() }
        #expect(!readUntil(launch.descriptor, contains: "\n").isEmpty)
        #expect(ended.wait(timeout: .now() + 10) == .success)
    }

    @Test
    func `the daemon's own environment reaches the program, and the client's does not`() throws {
        let launch = try openTerminal(TerminalRequest(executable: "/bin/sh"))
        defer { end(launch) }
        _ = send("printf 'TERM=%s PATH_HEAD=%s\\n' \"$TERM\" \"$PATH\"\n", to: launch.descriptor)
        let output = readUntil(launch.descriptor, contains: "TERM=xterm-256color")
        #expect(output.contains("TERM=xterm-256color") && output.contains("/usr/local/sbin"))
    }

    @Test
    func `a window-size change reaches the program`() throws {
        let launch = try openTerminal(TerminalRequest(executable: "/bin/sh", columns: 80, rows: 24))
        defer { end(launch) }
        var size = winsize(ws_row: 40, ws_col: 132, ws_xpixel: 0, ws_ypixel: 0)
        #expect(ioctl(launch.descriptor, TIOCSWINSZ, &size) == 0)
        _ = send("stty size\n", to: launch.descriptor)
        #expect(readUntil(launch.descriptor, contains: "40 132").contains("40 132"))
    }

    @Test
    func `nothing that is not an executable regular file starts`() throws {
        let scratch = Scratch()
        for bad in [scratch.file("notes.txt", contents: "hello", mode: 0o644), scratch.root, scratch.path("absent"), "sh"] {
            #expect(throws: FilaFailure.self) { _ = try openTerminal(TerminalRequest(executable: bad)) }
        }
    }

    @Test
    func `terminate ends a program that would otherwise sit there forever`() throws {
        let launch = try openTerminal(TerminalRequest(executable: "/bin/cat"))
        defer { close(launch.descriptor) }
        let pid = launch.process.processIdentifier
        #expect(kill(pid, 0) == 0)
        let ended = DispatchSemaphore(value: 0)
        launch.process.watch { ended.signal() }
        launch.process.terminate()
        #expect(ended.wait(timeout: .now() + 10) == .success && kill(pid, 0) != 0)
    }

    @Test
    func `The controlling terminal handles interruption and does not inherit daemon descriptors`() throws {
        let scratch = Scratch()
        let original = Darwin.open(scratch.file("private"), O_RDONLY)
        try #require(original >= 0)
        defer { close(original) }
        let privateDescriptor = fcntl(original, F_DUPFD, 100)
        try #require(privateDescriptor >= 100)
        defer { close(privateDescriptor) }
        let launch = try openTerminal(TerminalRequest())
        let ended = DispatchSemaphore(value: 0)
        launch.process.watch { ended.signal() }
        defer { close(launch.descriptor); launch.process.terminate(); #expect(ended.wait(timeout: .now() + 10) == .success) }
        try disableEcho(launch.descriptor)
        _ = send("test ! -e /dev/fd/\(privateDescriptor) && printf 'CLOSED\\n'; stty size </dev/tty; printf 'READY\\n'\n", to: launch.descriptor)
        let output = readUntil(launch.descriptor, contains: "READY")
        #expect(output.contains("CLOSED") && output.contains("24 80"))
        _ = send("sleep 30\n", to: launch.descriptor)
        usleep(200_000)
        _ = send("\u{03}printf 'INTERRUPTED\\n'\n", to: launch.descriptor)
        #expect(readUntil(launch.descriptor, contains: "INTERRUPTED").contains("INTERRUPTED"))
    }

    @Test
    func `cleanup waits for the kill grace when the leader exits before its child`() throws {
        let launch = try openTerminal(TerminalRequest(executable: "/bin/sh"))
        let holder = launch.process.processIdentifier
        let ended = DispatchGroup(), endedAt = Moment()
        ended.enter()
        launch.process.watch { endedAt.mark(); ended.leave() }
        defer { close(launch.descriptor); launch.process.terminate(); #expect(ended.wait(timeout: .now() + 10) == .success) }
        try disableEcho(launch.descriptor)
        try #require(fcntl(launch.descriptor, F_SETFL, O_NONBLOCK) == 0)
        let script = "set +H\nset +m; trap '' HUP; /bin/sleep 30 & child=$!; printf '\\nCHILD=%s\\n' \"$child\"; printf 'LEADER=%s\\n' \"$$\"; printf 'READY\\n'; wait\n"
        try #require(send(script, to: launch.descriptor) == script.utf8.count)
        let output = readUntil(launch.descriptor, contains: "READY")
        let lines = output.components(separatedBy: .newlines)
        let childLine = try #require(lines.first { $0.hasPrefix("CHILD=") }, "output: \(output)")
        let leaderLine = try #require(lines.first { $0.hasPrefix("LEADER=") })
        let child = try #require(pid_t(childLine.dropFirst(6)))
        let leader = try #require(pid_t(leaderLine.dropFirst(7)))
        try #require(child > 0 && getpgid(child) == leader)

        let killedAt = DispatchTime.now().uptimeNanoseconds
        try #require(kill(leader, SIGKILL) == 0)
        #expect(kill(child, 0) == 0)
        try #require(ended.wait(timeout: .now() + 10) == .success)
        let grace = Double(endedAt.nanoseconds - killedAt) / 1_000_000_000
        #expect(grace >= 0.9, "ended \(grace) s after leader")
        #expect(kill(leader, 0) != 0 && kill(holder, 0) != 0)
        let deadline = Date().addingTimeInterval(5)
        while kill(child, 0) == 0, Date() < deadline { usleep(10000) }
        #expect(kill(child, 0) != 0)
    }

    @Test
    func `a session reports the user it got, and the child is that user with no root in it`() throws {
        for user in TerminalUser.allCases {
            let launch = try openTerminal(TerminalRequest(executable: "/bin/sh", user: user))
            defer { end(launch) }
            #expect(launch.userIdentifier == getuid())
            _ = send("printf 'RUID=%s EUID=%s\\n' \"$(id -ru)\" \"$(id -u)\"\n", to: launch.descriptor)
            let expected = "RUID=\(getuid()) EUID=\(getuid())"
            #expect(readUntil(launch.descriptor, contains: expected).contains(expected))
            #expect(getuid() != 0)
        }
    }

    @Test
    func `nothing is dropped when there is nothing to drop`() throws {
        let layout = BootstrapLayout(installRoot: "")
        for user in TerminalUser.allCases {
            #expect(try TerminalPlan(request: TerminalRequest(user: user), layout: layout).credential == nil)
        }
    }

    @Test
    func `the account shell wins, with a bootstrap fallback for missing shells`() throws {
        let scratch = Scratch()
        scratch.directory("usr/libexec"); scratch.directory("bin"); scratch.directory("etc")
        scratch.file("bin/zsh", contents: "#!/bin/sh\n", mode: 0o755)
        scratch.file("bin/fish", contents: "#!/bin/sh\n", mode: 0o755)
        scratch.file("etc/passwd", contents: "tester:*:\(getuid()):\(getgid()):Tester:/:/bin/fish\n")
        let layout = BootstrapLayout(installRoot: scratch.root)
        let plan = try TerminalPlan(request: TerminalRequest(), layout: layout)
        #expect(plan.executable == scratch.path("bin/fish") && plan.environment["SHELL"] == "/bin/fish")
        #expect(plan.arguments == [scratch.path("bin/fish"), "-il"])

        scratch.file("etc/passwd", contents: "tester:*:\(getuid()):\(getgid()):Tester:/:/missing\n")
        #expect(try TerminalPlan(request: TerminalRequest(), layout: layout).executable == scratch.path("bin/zsh"))
    }

    @Test
    func `a script runs through the bootstrap's copy of the interpreter it names`() throws {
        let bootstrap = Scratch()
        bootstrap.directory("bin"); bootstrap.directory("usr/bin")
        let shell = bootstrap.file("bin/absent-sh", contents: "#!/bin/sh\n", mode: 0o755)
        let layout = BootstrapLayout(kind: .rootless(prefix: bootstrap.root))
        let scripts = Scratch()
        let script = try FilaPath.resolve(scripts.file("job.sh", contents: "#!/bin/absent-sh\necho hi\n", mode: 0o755))
        let plan = try TerminalPlan(request: TerminalRequest(executable: script, redirectsScriptInterpreter: true), layout: layout)
        #expect(Array(plan.arguments.suffix(2)) == [shell, script])
        #expect(try TerminalPlan(request: TerminalRequest(executable: script), layout: layout).arguments.last == script)
    }

    @Test
    func `a shebang that carries an argument is left to the kernel, not rewritten`() throws {
        let bootstrap = Scratch()
        bootstrap.directory("usr/bin")
        let bash = bootstrap.file("usr/bin/absent-bash", contents: "#!/bin/sh\n", mode: 0o755)
        let layout = BootstrapLayout(kind: .rootless(prefix: bootstrap.root))
        let scripts = Scratch()

        let flagged = try FilaPath.resolve(scripts.file("flagged.sh", contents: "#!/usr/bin/absent-bash -x\n", mode: 0o755))
        #expect(try TerminalPlan(request: TerminalRequest(executable: flagged, redirectsScriptInterpreter: true), layout: layout).arguments.last == flagged)

        let viaEnv = try FilaPath.resolve(scripts.file("env.sh", contents: "#!/usr/bin/env absent-bash\n", mode: 0o755))
        let resolved = try TerminalPlan(request: TerminalRequest(executable: viaEnv, redirectsScriptInterpreter: true), layout: layout)
        #expect(Array(resolved.arguments.suffix(2)) == [bash, viaEnv])

        for line in ["#!/usr/bin/env -S absent-bash -x\n", "#!/usr/bin/env NAME=value absent-bash\n", "#!/usr/bin/env absent-bash -x\n"] {
            let path = try FilaPath.resolve(scripts.file("spelled.sh", contents: line, mode: 0o755))
            #expect(try TerminalPlan(request: TerminalRequest(executable: path, redirectsScriptInterpreter: true), layout: layout).arguments.last == path)
        }
    }

    @Test
    func `an interpreter the jbroot does not ship is still found on the system filesystem`() throws {
        let jbroot = Scratch()
        jbroot.directory("usr/libexec"); jbroot.directory("rootfs/usr/bin")
        let system = jbroot.file("rootfs/usr/bin/absent-perl", contents: "#!/bin/sh\n", mode: 0o755)
        let layout = BootstrapLayout(installRoot: jbroot.root)
        let scripts = Scratch()
        let script = try FilaPath.resolve(scripts.file("job.pl", contents: "#!/usr/bin/absent-perl\n", mode: 0o755))
        let plan = try TerminalPlan(request: TerminalRequest(executable: script, redirectsScriptInterpreter: true), layout: layout)
        #expect(plan.executable == system && plan.arguments == [system, layout.systemPath(script)])
    }

    // Without O_NONBLOCK opening a FIFO blocks forever, hence the time limit.
    @Test(.timeLimit(.minutes(1)))
    func `the shebang read refuses a fifo instead of waiting for a writer`() throws {
        let scratch = Scratch()
        let fifo = scratch.root + "/pipe"
        try #require(mkfifo(fifo, 0o755) == 0)
        #expect(TerminalPlan.shebangInterpreter(of: fifo) == nil)
        let failure = #expect(throws: FilaFailure.self) {
            try TerminalPlan(request: TerminalRequest(executable: fifo, redirectsScriptInterpreter: true), layout: BootstrapLayout(installRoot: ""))
        }
        #expect(failure?.systemError == EACCES)
    }

    @Test
    func `a shebang naming an interpreter that is nowhere says which one`() throws {
        let scripts = Scratch()
        let script = scripts.file("job.sh", contents: "#!/usr/bin/absent-python\n", mode: 0o755)
        let failure = #expect(throws: FilaFailure.self) {
            try TerminalPlan(request: TerminalRequest(executable: script, redirectsScriptInterpreter: true), layout: BootstrapLayout(installRoot: ""))
        }
        #expect(failure?.path == "/usr/bin/absent-python" && failure?.systemError == ENOENT)
    }

    @Test
    func `a program with no shebang is still exec'd as itself`() throws {
        let plan = try TerminalPlan(request: TerminalRequest(executable: "/bin/echo", redirectsScriptInterpreter: true), layout: BootstrapLayout(installRoot: ""))
        #expect(plan.arguments.last == "/bin/echo")
    }

    @Test
    func `the bootstrap vocabulary keeps the two spellings apart`() {
        let rootful = BootstrapLayout(installRoot: "")
        #expect(rootful.bootstrapPath("/bin/zsh") == "/bin/zsh" && rootful.systemPath("/usr/bin") == "/usr/bin" && rootful.resolve("/bin/zsh") == "/bin/zsh")

        let scratch = Scratch()
        scratch.directory("usr/libexec")
        let roothide = BootstrapLayout(installRoot: scratch.root)
        #expect(roothide.bootstrapPath("/bin/zsh") == "/bin/zsh" && roothide.systemPath("/usr/bin") == "/rootfs/usr/bin" && roothide.resolve("/bin/zsh") == scratch.root + "/bin/zsh")

        let empty = Scratch()
        let notABootstrap = BootstrapLayout(installRoot: empty.root)
        #expect(notABootstrap.resolve("/bin/zsh") == "/bin/zsh" && notABootstrap.systemPath("/usr/bin") == "/usr/bin")
    }

    @Test
    func `a package falls back to direct dpkg when the account has no supported runnable shell`() throws {
        let scratch = Scratch()
        scratch.directory("usr/libexec"); scratch.directory("usr/bin")
        scratch.file("usr/bin/dpkg", contents: "#!/bin/sh\n", mode: 0o755)
        let outside = Scratch()
        let package = try FilaPath.resolve(outside.file("fila.deb"))
        let layout = BootstrapLayout(installRoot: scratch.root)

        let plan = try TerminalPlan(request: TerminalRequest(package: package), layout: layout)
        #expect(plan.executable == scratch.root + "/usr/bin/dpkg")
        #expect(plan.arguments == [scratch.root + "/usr/bin/dpkg", "-i", "/rootfs" + package])
        #expect(plan.credential == nil)

        scratch.directory("etc"); scratch.directory("bin")
        scratch.file("bin/unknown-shell", contents: "#!/bin/sh\n", mode: 0o755)
        for shell in ["", "/bin/zsh", "/bin/unknown-shell", "/bin/zsh\0ignored"] {
            scratch.file("etc/passwd", contents: "tester:*:\(getuid()):\(getgid()):Tester:/:\(shell)\n")
            let fallback = try TerminalPlan(request: TerminalRequest(package: package), layout: layout)
            #expect(fallback.executable == plan.executable && fallback.arguments == plan.arguments)
        }

        let empty = Scratch()
        for (request, customLayout) in [
            (TerminalRequest(package: package, user: .mobile), layout),
            (TerminalRequest(executable: "/bin/echo", package: package), layout),
            (TerminalRequest(package: outside.root), layout),
            (TerminalRequest(package: package), BootstrapLayout(installRoot: empty.root)),
        ] {
            #expect(throws: FilaFailure.self) { try TerminalPlan(request: request, layout: customLayout) }
        }
    }

    @Test(arguments: ["zsh", "fish"])
    func `package startup keeps kernel and bootstrap path spellings separate`(shell: String) throws {
        let bootstrap = Scratch()
        bootstrap.directory("usr/libexec"); bootstrap.directory("usr/bin"); bootstrap.directory("etc")
        bootstrap.file("usr/bin/dpkg", contents: "#!/bin/sh\n", mode: 0o755)
        bootstrap.file("usr/bin/\(shell)", contents: "#!/bin/sh\n", mode: 0o755)
        bootstrap.file("etc/passwd", contents: "tester:*:\(getuid()):\(getgid()):Tester:/:/usr/bin/\(shell)\n")
        let outside = Scratch(), package = outside.file("package.deb")
        let layout = BootstrapLayout(kind: .roothide(jbroot: bootstrap.root))
        let plan = try TerminalPlan(request: TerminalRequest(package: package), layout: layout)
        #expect(plan.executable == bootstrap.path("usr/bin/\(shell)") && plan.environment["SHELL"] == "/usr/bin/\(shell)")
        #expect(Array(plan.arguments.suffix(3)) == ["/usr/bin/dpkg", "-i", "/rootfs" + package])

        let inside = bootstrap.file("usr/bin/tool", contents: "#!/bin/sh\n", mode: 0o755)
        let external = outside.file("tool", contents: "#!/bin/sh\n", mode: 0o755)
        for target in [inside, external] {
            let execution = try TerminalPlan(request: TerminalRequest(executable: target), layout: layout)
            #expect(execution.arguments.last == (target == inside ? "/usr/bin/tool" : "/rootfs" + external))
        }
    }

    @Test(arguments: ["/bin/sh", "/bin/dash", "/bin/bash", "/bin/zsh", "/bin/ksh"])
    func `all execution modes load account startup files and preserve literal arguments`(shell: String) throws {
        try checkLoginEnvironment(shell: shell)
    }

    @Test(.enabled(if: TerminalPlan.isExecutableFile("/opt/homebrew/bin/fish")))
    func `fish execution uses its argv convention`() throws {
        try checkLoginEnvironment(shell: "/opt/homebrew/bin/fish")
    }

    @Test
    func `a failed shell startup does not retry installation directly`() throws {
        let bootstrap = Scratch()
        bootstrap.directory("etc"); bootstrap.directory("usr/bin")
        let home = bootstrap.directory("home")
        bootstrap.file("etc/passwd", contents: "tester:*:\(getuid()):\(getgid()):Tester:\(home):/bin/zsh\n")
        bootstrap.file("home/.zshenv", contents: "printf 'STARTUP_STOPPED\\n'\nexit 23\n")
        bootstrap.file("usr/bin/dpkg", contents: "#!/bin/sh\nprintf 'INSTALL_STARTED\\n'\n", mode: 0o755)
        let plan = try TerminalPlan(request: TerminalRequest(package: bootstrap.file("package.deb")), layout: BootstrapLayout(kind: .rootless(prefix: bootstrap.root)))
        let launch = try TerminalSpawn.run(plan, sessionHolder: TerminalSessionFixture.executable, columns: 80, rows: 24)
        defer { end(launch) }
        let output = readUntil(launch.descriptor, contains: "INSTALL_STARTED")
        #expect(output.contains("STARTUP_STOPPED") && !output.contains("INSTALL_STARTED"))
    }

    private func checkLoginEnvironment(shell: String) throws {
        let bootstrap = Scratch()
        bootstrap.directory("etc"); bootstrap.directory("usr/bin")
        let home = bootstrap.directory("home")
        bootstrap.directory("home/.config/fish")
        bootstrap.file("etc/passwd", contents: "tester:*:\(getuid()):\(getgid()):Tester:\(home):\(shell)\n")
        bootstrap.link("usr/bin/zsh", to: "/bin/zsh")
        bootstrap.file("home/.profile", contents: "export FILA_INIT_PID=$$\nexport FILA_INSTALL_TEST=login\ncase $- in *i*) FILA_INSTALL_TEST=login-interactive;; esac\n")
        bootstrap.file("home/.bash_profile", contents: ". \"$HOME/.profile\"\n")
        bootstrap.file("home/.zprofile", contents: "export FILA_INIT_PID=$$\nexport FILA_INSTALL_TEST=login\n")
        bootstrap.file("home/.zshrc", contents: "export FILA_INSTALL_TEST=$FILA_INSTALL_TEST-interactive\n")
        bootstrap.file("home/.config/fish/config.fish", contents: "set -gx FILA_INIT_PID $fish_pid\nif status is-login; and status is-interactive\n set -gx FILA_INSTALL_TEST login-interactive\nend\n")
        let body = #"""
        #!/bin/sh
        printf 'ARGC=%s\nFLAG=%s\nFILE=%s\nMARK=%s\nSHELL=%s\nPID=%s\nDONE\n' "$#" "$1" "$2" "$FILA_INSTALL_TEST" "$SHELL" "$([ "$FILA_INIT_PID" = "$$" ] && printf unchanged)"
        """#
        bootstrap.file("usr/bin/dpkg", contents: body, mode: 0o755)
        let package = bootstrap.file("雪 ' \" $HOME;[1]*\n.deb")
        let script = bootstrap.file("雪 ' \" $HOME;[1]*\n.sh", contents: body, mode: 0o755)
        for request in [
            TerminalRequest(package: package), TerminalRequest(executable: script),
            TerminalRequest(executable: script, redirectsScriptInterpreter: true), TerminalRequest(executable: "/usr/bin/env"),
        ] {
            let plan = try TerminalPlan(request: request, layout: BootstrapLayout(kind: .rootless(prefix: bootstrap.root)))
            let launch = try TerminalSpawn.run(plan, sessionHolder: TerminalSessionFixture.executable, columns: 120, rows: 24)
            defer { end(launch) }
            let binary = request.executable == "/usr/bin/env"
            let output = readUntil(launch.descriptor, contains: binary ? "FILA_INSTALL_TEST=login-interactive" : "DONE").replacingOccurrences(of: "\r\n", with: "\n")
            if binary {
                #expect(output.contains("FILA_INSTALL_TEST=login-interactive"), "\(output)")
            } else {
                let arguments = request.package == nil ? "ARGC=0\nFLAG=\nFILE=\n" : "ARGC=2\nFLAG=-i\nFILE=\(package)\n"
                #expect(output.contains(arguments + "MARK=login-interactive\nSHELL=\(shell)\nPID=unchanged\nDONE"), "\(output)")
            }
        }
    }
}

private final class Moment: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    var nanoseconds: UInt64 { lock.withLock { value } }
    func mark() { lock.withLock { value = DispatchTime.now().uptimeNanoseconds } }
}
