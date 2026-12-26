import UIKit

extension UIViewController {
    func promptForPath(initial: String, open: @escaping (String) -> Void) {
        let alert = UIAlertController.input(
            title: String(localized: "Go to Path"),
            message: String(localized: "Enter a path starting with a slash."),
            placeholder: String(localized: "Absolute path"),
            text: initial,
            confirmTitle: String(localized: "Go"),
            literal: true,
        ) { path in
            guard let path = FilaLink.canonical(path) else { return }
            open(path)
        }
        present(alert, animated: true)
    }
}
