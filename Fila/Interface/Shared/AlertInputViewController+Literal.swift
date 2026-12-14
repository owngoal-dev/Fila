import AlertController
import UIKit

extension AlertInputViewController {
    /// Disables smart punctuation and spell check on the package's private text field.
    func typingLiterally() -> Self {
        var pending: [UIView] = [contentView]
        while let view = pending.popLast() {
            if let field = view as? UITextField {
                field.smartQuotesType = .no
                field.smartDashesType = .no
                field.smartInsertDeleteType = .no
                field.spellCheckingType = .no
            }
            pending.append(contentsOf: view.subviews)
        }
        return self
    }
}
