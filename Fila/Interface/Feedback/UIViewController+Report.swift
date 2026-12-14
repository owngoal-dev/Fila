import AlertController
import FilaProtocol
import UIKit

extension UIViewController {
    func report(_ failure: FilaFailure) {
        guard failure.code != .success, failure.code != .cancelled else { return }
        var lines = [FailureMessage.text(for: failure)]
        if let path = failure.path, !path.isEmpty { lines.append(path) }
        presentMessage(FailureText.title(for: failure), message: lines.joined(separator: "\n\n"))
    }

    func presentMessage(_ title: String, message: String) {
        let alert = AlertViewController(title: .init(title), message: .init(message)) { context in
            context.allowSimpleDispose()
            context.addAction(title: String.LocalizationValue("OK"), attribute: .accent) { context.dispose() }
        }
        present(alert, animated: true)
    }
}
