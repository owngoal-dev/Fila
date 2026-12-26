import UIKit

extension UIAlertController {
    static func input(
        title: String,
        message: String,
        placeholder: String,
        text: String,
        cancelTitle: String = String(localized: "Cancel"),
        confirmTitle: String = String(localized: "Done"),
        literal: Bool = false,
        configureField: ((UITextField) -> Void)? = nil,
        onConfirm: @escaping (String) -> Void,
    ) -> UIAlertController {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = placeholder
            field.text = text
            if literal {
                field.smartQuotesType = .no
                field.smartDashesType = .no
                field.smartInsertDeleteType = .no
                field.spellCheckingType = .no
            }
            configureField?(field)
        }
        alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel))
        let confirm = UIAlertAction(title: confirmTitle, style: .default) { [weak alert] _ in
            onConfirm(alert?.textFields?.first?.text ?? "")
        }
        alert.addAction(confirm)
        alert.preferredAction = confirm
        return alert
    }
}
