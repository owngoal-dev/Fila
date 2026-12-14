#if canImport(UIKit)
    import Darwin
    import FilaBackendUI
    import FilaClient
    import FilaLog
    import FilaProtocol
    import Foundation
    import GhosttyTerminal
    import LocalAuthentication
    import SnapKit
    import Then
    import UIKit

    // Struct wrapper preserves @MainActor isolation across nonisolated cleanup without Swift 6 warnings.
    private struct TerminalExitHandler: Sendable {
        let run: @MainActor @Sendable () -> Void
    }

    public final class TerminalViewController: TabContentViewController {
        public private(set) var refusesLeaving = false

        private var canEndSession = false
        private let program: TerminalProgram
        private let redirectsScriptInterpreter: Bool
        private let link: any TerminalAccess
        private let onProcessExit: TerminalExitHandler?
        private let pump = PumpBox()
        private lazy var terminalView = TerminalView(frame: .zero)
        private let sessionNotice = UIListContentView(configuration: .groupedFooter())
        private let requestedUser: TerminalUser
        private var terminalIdentifier: TerminalIdentifier?
        private var hasStarted = false
        private var authentication: LAContext?
        private var startedAt = Date()
        private var isFinished = false

        private lazy var terminalController = TerminalController(
            theme: TerminalAppearance.theme,
            terminalConfiguration: TerminalConfiguration { builder in
                builder.withFontSize(TerminalAppearance.fontSize)
                builder.withCursorStyleBlink(true)
                builder.withCustom("abnormal-command-exit-runtime", "0")
            },
        )

        private lazy var session = InMemoryTerminalSession(
            write: { [pump] data in pump.pty?.send(data) },
            resize: { [pump] viewport in
                pump.columns = viewport.columns
                pump.rows = viewport.rows
                pump.pty?.resize(columns: viewport.columns, rows: viewport.rows)
            },
        )

        private lazy var statusLabel = UILabel().then {
            $0.numberOfLines = 0
            $0.textAlignment = .center
            $0.textColor = .label
            $0.font = .preferredFont(forTextStyle: .body)
            $0.adjustsFontForContentSizeCategory = true
        }

        public init(
            program: TerminalProgram,
            user: TerminalUser,
            redirectsScriptInterpreter: Bool = false,
            link: any TerminalAccess,
            onProcessExit: (@MainActor @Sendable () -> Void)? = nil,
        ) {
            self.program = program
            requestedUser = user
            self.redirectsScriptInterpreter = redirectsScriptInterpreter
            self.link = link
            self.onProcessExit = onProcessExit.map(TerminalExitHandler.init(run:))
            super.init(nibName: nil, bundle: nil)
            title = Self.name(of: program)
            trailingNavigationItems = [Self.actionsItem(menu: UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] done in
                    done([UIAction(
                        title: String(localized: "End Session", bundle: .module),
                        image: UIImage(systemName: "stop"),
                        attributes: self?.canEndSession == true ? .destructive : [.destructive, .disabled],
                    ) { [weak self] _ in self?.endSession() }])
                },
                settingsMenuElement,
            ]))]
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

        deinit {
            authentication?.invalidate()
            // Break pump -> pty -> session -> pump cycle before closing.
            let pty = pump.pty
            pump.pty = nil
            pty?.close()
            guard let identifier = terminalIdentifier else { return }
            Self.close(identifier, link: link, onProcessExit: onProcessExit)
        }

        override public func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = TerminalAppearance.background
            terminalView.do {
                $0.delegate = self
                $0.controller = terminalController
                $0.configuration = TerminalSurfaceOptions(backend: .inMemory(session), waitAfterCommand: false)
                $0.isHidden = true
            }
            sessionNotice.do {
                $0.setContentHuggingPriority(.required, for: .vertical)
                $0.setContentCompressionResistancePriority(.required, for: .vertical)
            }
            view.addSubview(terminalView)
            view.addSubview(sessionNotice)
            view.addSubview(statusLabel)
            terminalView.snp.makeConstraints { make in
                make.top.equalTo(view.safeAreaLayoutGuide)
                make.leading.trailing.equalToSuperview()
                make.bottom.equalTo(sessionNotice.snp.top)
            }
            sessionNotice.snp.makeConstraints { make in
                make.leading.trailing.equalToSuperview()
                make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
            }
            statusLabel.snp.makeConstraints { make in
                make.centerX.equalToSuperview()
                make.centerY.equalTo(view.safeAreaLayoutGuide)
                make.width.equalTo(view.readableContentGuide).offset(-32)
            }
        }

        override public func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            terminalView.fitToSize()
        }

        override public func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !hasStarted, !isFinished else { return }
            hasStarted = true
            statusLabel.text = String(localized: "Starting…", bundle: .module)
            canEndSession = true
            authenticateAndOpen()
        }

        override public func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if isBeingDismissed || isMovingFromParent || parent?.isMovingFromParent == true { teardown() }
        }

        private func authenticateAndOpen() {
            guard requestedUser == .root else { open(); return }
            let context = LAContext()
            var error: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
                if error?.domain == LAError.errorDomain, error?.code == LAError.passcodeNotSet.rawValue {
                    open()
                } else {
                    authenticationFailed(error)
                }
                return
            }
            authentication = context
            context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: String(localized: "Authenticate to run a terminal session as root.", bundle: .module),
            ) { [weak self] success, error in
                Task { @MainActor [weak self] in
                    guard let self, !self.isFinished else { return }
                    authentication = nil
                    if success { open() } else { authenticationFailed(error) }
                }
            }
        }

        private func authenticationFailed(_ error: Error?) {
            isFinished = true
            canEndSession = false
            statusLabel.text = error?.localizedDescription ?? String(localized: "Authentication failed.", bundle: .module)
            onProcessExit?.run()
        }

        private func open() {
            let program = program, link = link, columns = pump.columns, rows = pump.rows
            let user = requestedUser, redirectsScriptInterpreter = redirectsScriptInterpreter, onProcessExit = onProcessExit
            Task { [weak self] in
                while true {
                    guard self?.isFinished == false else { return }
                    do {
                        let terminal = try await link.openTerminal(
                            executable: program.executablePath,
                            package: program.packagePath,
                            user: user,
                            redirectsScriptInterpreter: redirectsScriptInterpreter,
                            workingDirectory: program.workingDirectory,
                            columns: columns,
                            rows: rows,
                        )
                        guard let self else {
                            Darwin.close(terminal.descriptor)
                            Self.close(terminal.identifier, link: link, onProcessExit: onProcessExit)
                            return
                        }
                        attach(terminal)
                        return
                    } catch let failure as FilaFailure where Self.isDaemonMissing(failure) {
                        guard await MainActor.run(body: { self?.isFinished == false }) else { return }
                        link.invalidate()
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    } catch {
                        FilaLog.warning("terminal could not start \(program.executablePath ?? "the shell"): \(error)")
                        await MainActor.run { self?.present(failure: error) }
                        return
                    }
                }
            }
        }

        private static func isDaemonMissing(_ failure: FilaFailure) -> Bool {
            failure.code == .operationFailed && failure.path == nil && (failure.systemError == ENOENT || failure.systemError == ECONNRESET)
        }

        private func attach(_ terminal: Terminal) {
            guard !isFinished else {
                Darwin.close(terminal.descriptor)
                Self.close(terminal.identifier, link: link, onProcessExit: onProcessExit)
                return
            }
            FilaLog.info("terminal attached, uid \(terminal.userIdentifier)")
            terminalIdentifier = terminal.identifier
            startedAt = Date()
            terminalView.isHidden = false
            guardAgainstDismissal(true)

            let pty = TerminalPTY(descriptor: terminal.descriptor)
            pty.onOutput = { [session] data in session.receive(data) }
            pty.onEnd = { [weak self] in Task { @MainActor in self?.programEnded() } }
            pump.pty = pty
            pty.resize(columns: pump.columns, rows: pump.rows)
            pty.start()

            statusLabel.text = nil
            showSessionNotice(terminal.isRoot
                ? String(localized: "Running as root", bundle: .module)
                : String(localized: "Running as mobile", bundle: .module))
        }

        private func guardAgainstDismissal(_ on: Bool) {
            guard case .installPackage = program else { return }
            refusesLeaving = on
            navigationItem.hidesBackButton = on
            navigationController?.interactivePopGestureRecognizer?.isEnabled = !on
        }

        private func programEnded() {
            guard !isFinished else { return }
            isFinished = true
            let elapsed = Date().timeIntervalSince(startedAt) * 1000
            FilaLog.info("terminal ended after \(Int(elapsed))ms")
            finishUI()
            session.finish(exitCode: 0, runtimeMilliseconds: UInt64(elapsed.rounded()))
            pump.pty?.close()
            pump.pty = nil
            releaseTerminal()
        }

        @objc private func endSession() {
            teardown()
            finishUI()
        }

        private func finishUI() {
            guardAgainstDismissal(false)
            terminalView.resignFirstResponder()
            statusLabel.text = nil
            showSessionNotice(String(localized: "Session ended", bundle: .module))
            canEndSession = false
        }

        private func teardown() {
            guard !isFinished else { return }
            isFinished = true
            if let authentication {
                authentication.invalidate()
                self.authentication = nil
                onProcessExit?.run()
            }
            pump.pty?.close()
            pump.pty = nil
            releaseTerminal()
        }

        private func releaseTerminal() {
            guard let identifier = terminalIdentifier else { return }
            terminalIdentifier = nil
            Self.close(identifier, link: link, onProcessExit: onProcessExit)
        }

        private nonisolated static func close(_ identifier: TerminalIdentifier, link: any TerminalAccess, onProcessExit: TerminalExitHandler?) {
            Task {
                let deadline = ProcessInfo.processInfo.systemUptime + 5
                do {
                    repeat {
                        if try await link.closeTerminal(identifier) {
                            await onProcessExit?.run()
                            return
                        }
                        guard onProcessExit != nil else { return }
                        try await Task.sleep(nanoseconds: 250_000_000)
                    } while ProcessInfo.processInfo.systemUptime < deadline
                } catch {}
            }
        }

        private func present(failure: Error) {
            isFinished = true
            canEndSession = false
            statusLabel.text = Self.message(for: failure)
        }

        private func showSessionNotice(_ text: String) {
            var content = UIListContentConfiguration.groupedFooter()
            content.text = text
            sessionNotice.configuration = content
        }

        private static func name(of program: TerminalProgram) -> String {
            switch program {
            case .loginShell: String(localized: "Terminal", bundle: .module)
            case let .executable(path), let .installPackage(path): (path as NSString).lastPathComponent
            }
        }

        private static func message(for failure: Error) -> String {
            let summary = String(localized: "This program could not be started. Check that it exists and can be run.", bundle: .module)
            guard let reason = (failure as? FilaFailure)?.systemErrorDescription else { return summary }
            return summary + "\n" + reason
        }
    }

    extension TerminalViewController: TerminalSurfaceTitleDelegate {
        public func terminalDidChangeTitle(_ title: String) {
            navigationItem.title = title.isEmpty ? Self.name(of: program) : title
        }
    }

    private final class PumpBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storedPTY: TerminalPTY?
        private var storedColumns: UInt16 = 80
        private var storedRows: UInt16 = 24

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock(); defer { lock.unlock() }; return body()
        }

        var pty: TerminalPTY? { get { locked { storedPTY } } set { locked { storedPTY = newValue } } }
        var columns: UInt16 { get { locked { storedColumns } } set { locked { storedColumns = newValue } } }
        var rows: UInt16 { get { locked { storedRows } } set { locked { storedRows = newValue } } }
    }

    private extension TerminalProgram {
        var executablePath: String? { if case let .executable(path) = self { path } else { nil } }
        var packagePath: String? { if case let .installPackage(path) = self { path } else { nil } }
        var workingDirectory: String? {
            switch self {
            case let .loginShell(directory): directory
            case let .executable(path), let .installPackage(path): (path as NSString).deletingLastPathComponent
            }
        }
    }
#endif
