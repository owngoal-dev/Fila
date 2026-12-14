#if canImport(UIKit)
    import FilaBackendUI
    import GhosttyTerminal
    import SnapKit
    import Then
    import UIKit

    public final class TerminalOutputViewController: TabContentViewController {
        public enum TextStyle: String {
            case plain = "0", bold = "1"
            case detail = "38;5;244"
            case heading = "1;38;5;32"
            case pass = "38;5;29"
            case passVerdict = "1;38;5;29"
            case fail = "1;38;5;196"
            case warning = "38;5;166"
        }

        private let terminalView = OutputView(frame: .zero)
        private var transcript = ""
        private let grid = Grid()
        private var column = 0
        private lazy var session = InMemoryTerminalSession(write: { _ in }, resize: { [grid] in grid.columns = Int($0.columns) })
        private let terminalController = TerminalController(
            theme: TerminalAppearance.theme,
            terminalConfiguration: TerminalConfiguration { builder in
                builder.withFontSize(TerminalAppearance.fontSize)
                builder.withCursorStyleBlink(false)
            },
        )

        public init() {
            super.init(nibName: nil, bundle: nil)
            trailingNavigationItems = [UIBarButtonItem(barButtonSystemItem: .action, target: self, action: #selector(share))]
            navigationItem.rightBarButtonItem?.isEnabled = false
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

        override public func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = TerminalAppearance.background
            terminalView.do {
                $0.controller = terminalController
                $0.configuration = TerminalSurfaceOptions(backend: .inMemory(session), waitAfterCommand: false)
            }
            view.addSubview(terminalView)
            terminalView.snp.makeConstraints { make in
                make.top.bottom.equalTo(view.safeAreaLayoutGuide)
                make.leading.trailing.equalToSuperview()
            }
            session.receive("\u{1B}[?25l")
        }

        override public func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            terminalView.fitToSize()
        }

        override public func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            terminalView.setSurfaceVisible(true)
        }

        override public func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            terminalView.setSurfaceVisible(false)
        }

        public func appendLine(_ text: String, style: TextStyle = .plain) {
            let clean = Self.printable(text)
            transcript += clean + "\n"
            let indent = column, width = grid.columns
            var lines: [String] = []
            for paragraph in clean.split(separator: "\n", omittingEmptySubsequences: false) {
                var rest = Substring(paragraph)
                let available = width - indent
                while width > 0, available > 0, rest.count > available {
                    let limit = rest.index(rest.startIndex, offsetBy: available)
                    let cut = rest[..<limit].lastIndex(of: " ").map { rest.index(after: $0) } ?? limit
                    lines.append(String(rest[..<cut]))
                    rest = rest[cut...].drop { $0 == " " }
                }
                lines.append(String(rest))
            }
            render(lines.joined(separator: "\n" + String(repeating: " ", count: indent)), style: style)
            render("\n", style: .plain)
        }

        public func append(_ text: String, style: TextStyle = .plain) {
            let clean = Self.printable(text)
            transcript += clean
            render(clean, style: style)
        }

        private static func printable(_ text: String) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t"
            }))
        }

        private func render(_ clean: String, style: TextStyle) {
            loadViewIfNeeded()
            navigationItem.rightBarButtonItem?.isEnabled = !transcript.isEmpty
            column = clean.lastIndex(of: "\n")
                .map { clean.distance(from: clean.index(after: $0), to: clean.endIndex) } ?? column + clean.count
            let body = clean.replacingOccurrences(of: "\n", with: "\r\n")
            session.receive(style == .plain ? body : "\u{1B}[\(style.rawValue)m" + body + "\u{1B}[0m")
        }

        @objc private func share() {
            guard !transcript.isEmpty, presentedViewController == nil else { return }
            let controller = UIActivityViewController(activityItems: [transcript], applicationActivities: nil)
            controller.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItem
            present(controller, animated: true)
        }

        private final class Grid: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            var columns: Int {
                get { lock.lock(); defer { lock.unlock() }; return value }
                set { lock.lock(); defer { lock.unlock() }; value = newValue }
            }
        }

        private final class OutputView: TerminalView {
            override var canBecomeFirstResponder: Bool { false }
        }
    }
#endif
