import AlertController
import UIKit

extension UIViewController {
    func promptForPath(initial: String, open: @escaping (String) -> Void) {
        let alert = AlertInputViewController(
            title: String.LocalizationValue("Go to Path"),
            message: String.LocalizationValue("Enter a path starting with a slash."),
            placeholder: String.LocalizationValue("Absolute path"),
            text: initial,
            doneButtonText: String.LocalizationValue("Go"),
            onConfirm: { path in
                guard let path = FilaLink.canonical(path) else { return }
                open(path)
            },
        ).typingLiterally()
        present(alert, animated: true)
    }
}
