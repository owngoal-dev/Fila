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
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let ok = UIAlertAction(title: String(localized: "OK"), style: .default)
        alert.addAction(ok)
        alert.preferredAction = ok
        present(alert, animated: true)
    }
}
