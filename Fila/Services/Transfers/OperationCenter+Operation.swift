import FilaProtocol
import Foundation

@MainActor
extension OperationCenter {
    enum Kind: String {
        case copy, move, trash, delete, compress, extract, rename, create, attributes, download

        var isInstant: Bool {
            switch self {
            case .rename, .create, .attributes: true
            default: false
            }
        }

        init?(jobKind: FilaJobKind) {
            switch jobKind {
            case .copy: self = .copy
            case .move: self = .move
            case .delete: self = .delete
            case .compress: self = .compress
            case .extract: self = .extract
            case .restore: self = .move
            case .search: return nil
            }
        }
    }

    enum Feedback { case automatic, silent, successOnly }

    enum State {
        case running(JobProgress?)
        case finished(FilaFailure)
        case interrupted
    }

    enum Control {
        case job(UInt64)
        case task(Task<Void, Never>)
    }

    struct Undo {
        let title: String
        let perform: () async throws -> Void
    }

    struct Operation: Identifiable {
        var id = UUID()
        let kind: Kind
        var title: String
        var subtitle: String
        var logSubject: String?
        var state: State
        var affected: [String]
        var control: Control?
        var persistsInDaemon = false
        var undo: Undo?
        var feedback: Feedback = .automatic
        var skippedItems: Int64 = 0
        /// Explains a failure that has no `FilaFailure` code of its own.
        var failureMessage: String?
        var whenFinished: ((FilaFailure) -> Void)?

        var logged: String { logSubject ?? subtitle }

        var isRunning: Bool {
            if case .running = state { return true }
            return false
        }

        var progress: JobProgress? {
            if case let .running(progress) = state { return progress }
            return nil
        }

        var succeeded: Bool {
            if case let .finished(failure) = state { return failure.code == .success }
            return false
        }

        var failure: FilaFailure? {
            guard case let .finished(failure) = state,
                  failure.code != .success, failure.code != .cancelled else { return nil }
            return failure
        }

        var failureSummary: String? { failure.map { failureMessage ?? FailureText.summary(for: $0) } }

        @MainActor var completionNotice: String {
            guard kind == .download, let inbox = FileSession.shared.local.environment.inboxDirectory,
                  affected == [inbox] else { return kind.completionTitle }
            return String(localized: "Downloaded to Inbox")
        }

        var isCancellable: Bool { isRunning && control != nil && !kind.isInstant }

        var isDaemonJob: Bool {
            if case .job = control { return true }
            return false
        }

        /// Condenses long absolute destination paths (such as app containers) to the folder name
        /// for compact surfaces like the floating panel and system notification banners.
        var shortSubtitle: String {
            guard let arrow = subtitle.range(of: " → ") else { return subtitle }
            let left = String(subtitle[..<arrow.lowerBound])
            let right = String(subtitle[arrow.upperBound...])
            guard right.hasPrefix("/"), right != "/" else { return subtitle }
            let name = (right as NSString).lastPathComponent
            return name.isEmpty ? subtitle : "\(left) → \(name)"
        }
    }

    static func describeForLog(_ paths: [String], destination: String? = nil) -> String {
        var line = paths.prefix(4).joined(separator: ", ")
        if paths.count > 4 { line += " +\(paths.count - 4) more" }
        return line + (destination.map { " → " + $0 } ?? "")
    }

    static func describe(_ paths: [String], destination: String? = nil) -> String {
        let what = paths.count == 1
            ? (paths[0] as NSString).lastPathComponent
            : String(localized: "\(paths.count) items")
        return destination.map { what + " → " + $0 } ?? what
    }
}

extension OperationCenter.Kind {
    var runningTitle: String {
        switch self {
        case .copy: String(localized: "Copying…")
        case .move: String(localized: "Moving…")
        case .trash: String(localized: "Moving to Trash…")
        case .delete: String(localized: "Deleting…")
        case .compress: String(localized: "Compressing…")
        case .extract: String(localized: "Extracting…")
        case .rename: String(localized: "Renaming…")
        case .create: String(localized: "Creating…")
        case .attributes: String(localized: "Changing Attributes…")
        case .download: String(localized: "Downloading…")
        }
    }

    var completionTitle: String {
        switch self {
        case .copy: String(localized: "Copied")
        case .move: String(localized: "Moved")
        case .trash: String(localized: "Moved to Trash")
        case .delete: String(localized: "Deleted")
        case .compress: String(localized: "Compressed")
        case .extract: String(localized: "Extracted")
        case .rename: String(localized: "Renamed")
        case .create: String(localized: "Created")
        case .attributes: String(localized: "Attributes Changed")
        case .download: String(localized: "Downloaded")
        }
    }

    var symbol: String {
        switch self {
        case .copy: "doc.on.doc"
        case .move: "scissors"
        case .trash, .delete: "trash"
        case .compress: "doc.zipper"
        case .extract: "arrow.down.to.line"
        case .rename: "pencil"
        case .create: "plus"
        case .attributes: "doc.badge.gearshape"
        case .download: "arrow.down.circle"
        }
    }
}
