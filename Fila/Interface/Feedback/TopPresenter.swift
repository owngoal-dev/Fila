import UIKit

@MainActor
enum TopPresenter {
    static func whenReady(from root: UIViewController? = nil, _ present: @escaping (UIViewController) -> Void) {
        let retry = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { whenReady(from: root, present) } }
        guard var top = root ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .keyWindow?.rootViewController
        else { return retry() }
        while let presented = top.presentedViewController { top = presented }
        guard top.transitionCoordinator == nil,
              !(top is OperationCoverViewController),
              !top.children.contains(where: { $0 is OperationCoverViewController }) else { return retry() }
        present(top)
    }
}
