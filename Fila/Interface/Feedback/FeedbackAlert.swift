import UIKit

@MainActor
enum FeedbackAlert {
    static func show(_ title: String, message: String, offersSettings: Bool = false) {
        DispatchQueue.main.async { TopPresenter.whenReady { $0.presentMessage(title, message: message, offersSettings: offersSettings) } }
    }
}
