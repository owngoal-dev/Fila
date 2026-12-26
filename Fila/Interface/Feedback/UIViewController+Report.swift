import FilaProtocol
import UIKit

extension UIViewController {
    func report(_ failure: FilaFailure) {
        guard failure.code != .success, failure.code != .cancelled else { return }
        var lines = [FailureMessage.text(for: failure)]
        if let path = failure.path, !path.isEmpty { lines.append(path) }
        presentMessage(FailureText.title(for: failure), message: lines.joined(separator: "\n\n"))
    }

    func presentMessage(_ title: String, message: String, offersSettings: Bool = false) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let ok = UIAlertAction(title: String(localized: "OK"), style: .default)
        alert.addAction(ok)
        if offersSettings {
            alert.addAction(UIAlertAction(title: String(localized: "Open Settings"), style: .default) { _ in
                URL(string: UIApplication.openSettingsURLString).map { UIApplication.shared.open($0) }
            })
        }
        alert.preferredAction = ok
        present(alert, animated: true)
    }
}
