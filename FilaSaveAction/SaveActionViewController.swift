import FilaFileOps
import FilaProtocol
import SnapKit
import Then
import UIKit
import UniformTypeIdentifiers

private enum SaveActionError: LocalizedError {
    case missingAppGroup
    case noItems
    case tooManyItems(Int)
    case unsupportedItem

    var errorDescription: String? {
        switch self {
        case .missingAppGroup:
            String(localized: "Fila’s shared Inbox is unavailable. Make sure Fila and Save to Fila are signed with the same App Group.")
        case .noItems:
            String(localized: "No files were provided to save.")
        case let .tooManyItems(limit):
            String(localized: "Unable to save more than \(limit) files at once.")
        case .unsupportedItem:
            String(localized: "This item cannot be saved to Fila.")
        }
    }
}

final class SaveActionViewController: UIViewController {
    private static let maximumItems = 100

    private var started = false
    private let status = UILabel().then {
        $0.text = String(localized: "Saving to Fila…")
        $0.font = .preferredFont(forTextStyle: .body)
        $0.adjustsFontForContentSizeCategory = true
        $0.numberOfLines = 0
        $0.textAlignment = .center
    }
    private let done = UIButton(type: .system)
    private let activity = UIActivityIndicatorView(style: .medium)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        done.do {
            $0.setTitle(String(localized: "Done"), for: .normal)
            $0.addTarget(self, action: #selector(finish), for: .touchUpInside)
            $0.isHidden = true
        }
        let title = UILabel().then {
            $0.text = String(localized: "Save to Fila")
            $0.font = .preferredFont(forTextStyle: .title2)
            $0.adjustsFontForContentSizeCategory = true
            $0.textAlignment = .center
        }
        activity.isAccessibilityElement = false
        activity.startAnimating()
        let stack = UIStackView(arrangedSubviews: [title, activity, status, done]).then {
            $0.axis = .vertical
            $0.spacing = 20
        }
        view.addSubview(stack)
        stack.snp.makeConstraints {
            $0.leading.trailing.equalTo(view.layoutMarginsGuide)
            $0.centerY.equalToSuperview()
        }
        done.snp.makeConstraints { $0.height.greaterThanOrEqualTo(44) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Task { [weak self] in
            var saved = 0
            var firstError: Error?
            do {
                guard !providers.isEmpty else { throw SaveActionError.noItems }
                guard providers.count <= Self.maximumItems else { throw SaveActionError.tooManyItems(Self.maximumItems) }
                guard let group = SharedInbox.containerURL() else { throw SaveActionError.missingAppGroup }
                let inbox = try SharedInbox.directory(in: group)
                for (index, provider) in providers.enumerated() {
                    if providers.count > 1 {
                        self?.status.text = String(localized: "Saving \(index + 1) of \(providers.count) files to Fila…")
                    }
                    do {
                        try await Self.save(provider, into: inbox)
                        saved += 1
                    } catch {
                        if firstError == nil { firstError = error }
                    }
                }
                if let firstError { throw firstError }
                self?.status.text = String(localized: "Saved to Fila’s Inbox. Open Fila to view or move the files.")
            } catch {
                self?.status.text = String(localized: "Unable to save all files. Open Fila to view any that were saved.") + "\n"
                    + String(localized: "Saved \(saved) of \(providers.count) files to Fila’s Inbox.")
                    + "\n\n" + error.localizedDescription
            }
            self?.activity.stopAnimating()
            self?.done.isHidden = false
        }
    }

    @objc private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }

    private static func save(_ provider: NSItemProvider, into inbox: URL) async throws {
        // Read before crossing into the provider's non-Sendable callback queue.
        let suggestedName = provider.suggestedName
        let dataType = preferredDataType(for: provider)
        let preferredExtension = dataType.flatMap { UTType($0)?.preferredFilenameExtension }
        var lastError: Error?

        if let dataType {
            do {
                try await saveFileRepresentation(
                    provider,
                    typeIdentifier: dataType,
                    suggestedName: suggestedName,
                    preferredExtension: preferredExtension,
                    into: inbox,
                )
                return
            } catch {
                lastError = error
            }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            do {
                try await saveFileURLItem(
                    provider,
                    suggestedName: suggestedName,
                    preferredExtension: preferredExtension,
                    into: inbox,
                )
                return
            } catch {
                if lastError == nil { lastError = error }
            }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.item.identifier) {
            do {
                try await saveFileRepresentation(
                    provider,
                    typeIdentifier: UTType.item.identifier,
                    suggestedName: suggestedName,
                    preferredExtension: preferredExtension,
                    into: inbox,
                )
                return
            } catch {
                if lastError == nil { lastError = error }
            }
        }

        if let dataType {
            do {
                try await saveDataRepresentation(
                    provider,
                    typeIdentifier: dataType,
                    suggestedName: suggestedName,
                    preferredExtension: preferredExtension,
                    into: inbox,
                )
                return
            } catch {
                if lastError == nil { lastError = error }
            }
        }

        throw lastError ?? SaveActionError.unsupportedItem
    }

    private static func preferredDataType(for provider: NSItemProvider) -> String? {
        let generic: Set<String> = [UTType.data.identifier, UTType.item.identifier, UTType.content.identifier]
        let candidates = provider.registeredTypeIdentifiers.filter { identifier in
            guard let utType = UTType(identifier) else { return false }
            return utType.conforms(to: .data) && !utType.conforms(to: .url)
        }
        return candidates.first { !generic.contains($0) } ?? candidates.first
    }

    private static func saveFileRepresentation(
        _ provider: NSItemProvider,
        typeIdentifier: String,
        suggestedName: String?,
        preferredExtension: String?,
        into inbox: URL,
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                do {
                    guard let url, url.isFileURL else { throw error ?? SaveActionError.unsupportedItem }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let name = SharedInbox.sanitizedName(suggestedName, fallback: url.lastPathComponent)
                    try SharedInbox.save(url, suggestedName: name, in: inbox, preferredExtension: preferredExtension)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func saveFileURLItem(
        _ provider: NSItemProvider,
        suggestedName: String?,
        preferredExtension: String?,
        into inbox: URL,
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                do {
                    guard let url = extractFileURL(from: item) else { throw error ?? SaveActionError.unsupportedItem }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let name = SharedInbox.sanitizedName(suggestedName, fallback: url.lastPathComponent)
                    try SharedInbox.save(url, suggestedName: name, in: inbox, preferredExtension: preferredExtension)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func saveDataRepresentation(
        _ provider: NSItemProvider,
        typeIdentifier: String,
        suggestedName: String?,
        preferredExtension: String?,
        into inbox: URL,
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, error in
                do {
                    guard let data else { throw error ?? SaveActionError.unsupportedItem }
                    let temporary = FileManager.default.temporaryDirectory
                        .appendingPathComponent(".fila-action-" + UUID().uuidString)
                    try data.write(to: temporary, options: .atomic)
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    let name = SharedInbox.sanitizedName(suggestedName, fallback: "Untitled")
                    try SharedInbox.save(temporary, suggestedName: name, in: inbox, preferredExtension: preferredExtension)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func extractFileURL(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL, url.isFileURL { return url }
        if let url = item as? NSURL, url.isFileURL { return url as URL }
        if let data = item as? Data,
           let url = URL(dataRepresentation: data, relativeTo: nil),
           url.isFileURL
        {
            return url
        }
        if let string = item as? String {
            if let url = URL(string: string), url.isFileURL { return url }
            if string.hasPrefix("/") { return URL(fileURLWithPath: string) }
        }
        return nil
    }
}
