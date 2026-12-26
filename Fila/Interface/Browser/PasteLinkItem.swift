import UIKit

/// The navigation bar button that downloads the link on the system pasteboard. Whether there is one is
/// answered by pattern detection, which reads nothing and so never asks the user for permission.
@MainActor
final class PasteLinkItem: NSObject {
    private(set) lazy var barItem = UIBarButtonItem.icon(
        systemName: "link.badge.plus",
        title: String(localized: "Download Copied Link"),
    ) { [weak self] in
        UIPasteboard.general.string.map { self?.receive($0) }
    }

    private(set) var isAvailable = false {
        didSet { if isAvailable != oldValue { availabilityChanged() } }
    }

    private let availabilityChanged: () -> Void
    private let receive: (String) -> Void
    private var inspectedChange: Int?

    init(availabilityChanged: @escaping () -> Void, receive: @escaping (String) -> Void) {
        self.availabilityChanged = availabilityChanged
        self.receive = receive
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(refresh), name: UIPasteboard.changedNotification, object: nil)
        center.addObserver(self, selector: #selector(refresh), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc func refresh() {
        let pasteboard = UIPasteboard.general
        let change = pasteboard.changeCount
        guard change != inspectedChange else { return }
        inspectedChange = change
        guard pasteboard.numberOfItems == 1 else { return isAvailable = false }
        Task { [weak self] in
            let detected = try? await pasteboard.detectedPatterns(for: [\.probableWebURL])
            guard let self, inspectedChange == change else { return }
            isAvailable = detected?.contains(\.probableWebURL) == true
        }
    }
}
