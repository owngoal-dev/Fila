import SPIndicator
import Then
import UIKit

@MainActor
enum Toast {
    private static let presenter = Presenter()
    static func show(_ title: String) { presenter.enqueue(title) }
}

@MainActor
private final class Presenter {
    private static let sceneAttempts = 10
    private var queue: [String] = []
    private var window: PassthroughWindow?
    private var indicator: SPIndicatorView?
    private var waiting: Task<Void, Never>?

    func enqueue(_ title: String) {
        queue.append(title)
        guard window == nil, waiting == nil else { return }
        showNext(attempt: 0)
    }

    private func showNext(attempt: Int) {
        waiting = nil
        guard window == nil, let title = queue.first else { return }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        else {
            guard attempt < Self.sceneAttempts else { queue.removeAll(); return }
            waiting = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                self?.showNext(attempt: attempt + 1)
            }
            return
        }
        queue.removeFirst()

        let host = PassthroughWindow(windowScene: scene).then {
            $0.windowLevel = .alert + 1
            $0.backgroundColor = .clear
            $0.rootViewController = UIViewController().then { $0.view.backgroundColor = .clear }
            $0.isHidden = false
            $0.layoutIfNeeded()
        }
        window = host

        let indicator = SPIndicatorView(title: title, message: nil, preset: .done).then {
            $0.titleLabel?.adjustsFontForContentSizeCategory = true
            $0.titleLabel?.numberOfLines = 1
            $0.isAccessibilityElement = true
            $0.accessibilityLabel = title
            $0.presentWindow = host
        }
        self.indicator = indicator
        indicator.present(duration: 3, haptic: .none) { [weak self, weak indicator] in
            guard let self, self.indicator === indicator else { return }
            self.indicator = nil
            host.isHidden = true
            window = nil
            showNext(attempt: 0)
        }
        UIAccessibility.post(notification: .announcement, argument: title)
    }
}

private final class PassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self || hit === rootViewController?.view ? nil : hit
    }
}
