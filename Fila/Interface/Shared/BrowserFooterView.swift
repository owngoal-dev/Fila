import FilaBackendUI
import SnapKit
import Then
import UIKit

final class BrowserFooterView: UICollectionReusableView {
    struct Fact {
        let text: String
        let action: () -> Void
    }

    private let stack = UIStackView()
    private let slack = UIView()
    private var buttons: [UIButton] = []
    private var leadingInset: Constraint?
    private var trailingInset: Constraint?

    var facts: [Fact] = [] {
        didSet { render() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        slack.setContentHuggingPriority(.init(1), for: .horizontal)
        slack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        stack.do {
            $0.axis = .horizontal
            $0.spacing = FilaUI.Spacing.small
            $0.addArrangedSubview(slack)
        }
        addSubview(stack)
        stack.snp.makeConstraints {
            leadingInset = $0.leading.equalTo(safeAreaLayoutGuide).offset(FilaUI.Spacing.large).constraint
            trailingInset = $0.trailing.equalTo(safeAreaLayoutGuide).offset(-FilaUI.Spacing.large).constraint
            $0.top.bottom.equalToSuperview().inset(FilaUI.Spacing.large)
        }
        isAccessibilityElement = false
        render()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let margin = FilaUI.horizontalListMargin(for: traitCollection, containerWidth: window?.bounds.width ?? bounds.width)
        leadingInset?.update(offset: margin)
        trailingInset?.update(offset: -margin)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    private func render() {
        buttons.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        buttons = facts.map { fact in
            // Attributed title on plain button: UIButton.Configuration drops the underline on device.
            let button = UIButton(type: .system)
            button.setAttributedTitle(NSAttributedString(string: fact.text, attributes: [
                .font: UIFont.preferredFont(forTextStyle: .footnote),
                .foregroundColor: UIColor.secondaryLabel,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ]), for: .normal)
            button.addAction(UIAction { _ in fact.action() }, for: .touchUpInside)
            for event in [UIControl.Event.touchDown, .touchDragEnter] {
                button.addAction(UIAction { [weak button] _ in button?.alpha = 0.5 }, for: event)
            }
            for event in [UIControl.Event.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit] {
                button.addAction(UIAction { [weak button] _ in button?.alpha = 1 }, for: event)
            }
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            return button
        }
        buttons.forEach(stack.addArrangedSubview)
    }

    // Fade stack (not self, whose alpha the collection layout controls) after initial diff settles.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(reveal), object: nil)
        stack.layer.removeAllAnimations()
        stack.alpha = 0
        if window != nil { perform(#selector(reveal), with: nil, afterDelay: 1) }
    }

    @objc private func reveal() {
        UIView.animate(withDuration: 0.25) { self.stack.alpha = 1 }
    }
}
