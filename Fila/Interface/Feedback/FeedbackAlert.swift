import UIKit

@MainActor
enum FeedbackAlert {
    static func show(_ title: String, message: String) {
        DispatchQueue.main.async { TopPresenter.whenReady { $0.presentMessage(title, message: message) } }
    }
}
