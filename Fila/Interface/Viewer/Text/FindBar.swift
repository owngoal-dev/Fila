import FilaBackendUI
import SnapKit
import Then
import UIKit

final class FindBar: UIView {
    var onFind: ((String, Bool) -> Void)?
    var onDismiss: (() -> Void)?

    private let field = UITextField()
    private let result = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground

        field.do {
            $0.placeholder = String(localized: "Find")
            $0.font = .preferredFont(forTextStyle: .body)
            $0.adjustsFontForContentSizeCategory = true
            $0.borderStyle = .roundedRect
            $0.autocorrectionType = .no
            $0.autocapitalizationType = .none
            $0.returnKeyType = .search
            $0.setContentHuggingPriority(UILayoutPriority(249), for: .horizontal)
            $0.addAction(UIAction { [weak self] _ in self?.onFind?(self?.field.text ?? "", true) }, for: .editingDidEndOnExit)
        }

        func navButton(symbol: String, label: String, forwards: Bool) -> UIButton {
            UIButton(type: .system).then {
                $0.setImage(UIImage(systemName: symbol), for: .normal)
                $0.accessibilityLabel = label
                $0.addAction(UIAction { [weak self] _ in self?.onFind?(self?.field.text ?? "", forwards) }, for: .touchUpInside)
                $0.snp.makeConstraints {
                    $0.width.equalTo(FilaUI.minimumTapTarget)
                    $0.height.greaterThanOrEqualTo(FilaUI.minimumTapTarget)
                }
            }
        }
        let backward = navButton(symbol: "chevron.up", label: String(localized: "Find Previous"), forwards: false)
        let forward = navButton(symbol: "chevron.down", label: String(localized: "Find Next"), forwards: true)
        let done = UIButton(type: .system).then {
            $0.setTitle(String(localized: "Done"), for: .normal)
            $0.addAction(UIAction { [weak self] _ in self?.onDismiss?() }, for: .touchUpInside)
            $0.snp.makeConstraints { $0.size.greaterThanOrEqualTo(FilaUI.minimumTapTarget) }
        }

        result.do {
            $0.font = .preferredFont(forTextStyle: .caption1)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.textAlignment = .center
            $0.isHidden = true
        }
        let controls = UIStackView(arrangedSubviews: [field, backward, forward, done]).then {
            $0.spacing = FilaUI.Spacing.compact
            $0.alignment = .center
        }
        let stack = UIStackView(arrangedSubviews: [controls, result]).then {
            $0.axis = .vertical
            $0.spacing = FilaUI.Spacing.compact
        }
        addSubview(stack)
        stack.snp.makeConstraints {
            $0.leading.trailing.equalTo(layoutMarginsGuide)
            $0.top.equalToSuperview().offset(FilaUI.Spacing.small)
            $0.bottom.equalTo(safeAreaLayoutGuide).offset(-FilaUI.Spacing.small).priority(.high)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    func becomeFirstResponderOnField() { field.becomeFirstResponder() }

    func showResult(_ text: String?) {
        result.text = text
        result.isHidden = text == nil
    }
}
