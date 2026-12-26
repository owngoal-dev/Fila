import UIKit

@MainActor
enum PermanentDeleteConfirmation {
    static func present(
        from presenter: UIViewController,
        title: String,
        message: String,
        confirmTitle: String = String(localized: "Delete Permanently"),
        confirm: @escaping () -> Void,
    ) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: confirmTitle, style: .destructive) { _ in confirm() })
        presenter.present(alert, animated: true)
    }
}
