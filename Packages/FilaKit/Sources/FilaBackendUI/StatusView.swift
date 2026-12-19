#if canImport(UIKit)
    import SnapKit
    import Then
    import UIKit

    public final class StatusView: UIView {
        public enum Content: Equatable {
            case loading(String, detail: String? = nil)
            case message(symbol: String, artwork: String? = nil, title: String, detail: String? = nil, button: String? = nil)
        }

        public var action: (() -> Void)?
        public static let revealDelay: TimeInterval = 0.35
        private let followsKeyboard: Bool

        public var content: Content {
            didSet {
                guard content != oldValue else { return }
                apply()
            }
        }

        private let spinner = UIActivityIndicatorView(style: .large)
        private let symbolView = UIImageView()
        private let titleLabel = UILabel()
        private let detailLabel = UILabel()
        private let band = UIView()
        private lazy var button = UIButton(configuration: .borderedProminent(), primaryAction: UIAction { [weak self] _ in
            self?.action?()
        })

        public init(content: Content, followsKeyboard: Bool = false) {
            self.content = content
            self.followsKeyboard = followsKeyboard
            super.init(frame: .zero)
            build()
            apply()
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

        private func build() {
            spinner.hidesWhenStopped = true
            symbolView.do {
                $0.contentMode = .scaleAspectFit
                $0.tintColor = .secondaryLabel
                $0.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 34, weight: .light)
            }
            titleLabel.do { $0.font = .preferredFont(forTextStyle: .headline); $0.textColor = .label }
            detailLabel.do { $0.font = .preferredFont(forTextStyle: .subheadline); $0.textColor = .secondaryLabel }
            for label in [titleLabel, detailLabel] {
                label.numberOfLines = 0
                label.textAlignment = .center
                label.lineBreakMode = .byWordWrapping
                label.adjustsFontForContentSizeCategory = true
            }

            let stack = UIStackView(arrangedSubviews: [symbolView, titleLabel, detailLabel, button]).then {
                $0.axis = .vertical
                $0.alignment = .center
                $0.spacing = FilaUI.Spacing.small
                $0.setCustomSpacing(FilaUI.Spacing.medium, after: symbolView)
                $0.setCustomSpacing(FilaUI.Spacing.large, after: detailLabel)
            }
            addSubview(band)
            addSubview(stack)
            addSubview(spinner)
            spinner.snp.makeConstraints { make in
                make.centerX.equalTo(safeAreaLayoutGuide)
                make.bottom.equalTo(stack.snp.top).offset(-FilaUI.Spacing.small)
            }
            symbolView.snp.makeConstraints { make in
                make.width.lessThanOrEqualTo(96)
                make.height.equalTo(symbolView.snp.width)
            }
            stack.snp.makeConstraints { make in
                make.centerX.equalTo(safeAreaLayoutGuide)
                make.centerY.equalTo(band.snp.centerY)
                make.leading.greaterThanOrEqualTo(safeAreaLayoutGuide).offset(FilaUI.Spacing.large)
                make.trailing.lessThanOrEqualTo(safeAreaLayoutGuide).offset(-FilaUI.Spacing.large)
                make.width.lessThanOrEqualTo(320)
                make.width.equalTo(safeAreaLayoutGuide).offset(-2 * FilaUI.Spacing.large).priority(.high)
            }
            layoutBand(safeAreaTop: nil, safeAreaBottom: nil)
        }

        private func layoutBand(safeAreaTop: ConstraintItem?, safeAreaBottom: ConstraintItem?) {
            band.snp.remakeConstraints { make in
                make.top.equalTo(snp.top).priority(.low)
                make.top.greaterThanOrEqualTo(snp.top)
                if let safeAreaTop { make.top.greaterThanOrEqualTo(safeAreaTop) }
                make.bottom.equalTo(snp.bottom).priority(.low)
                make.bottom.lessThanOrEqualTo(snp.bottom)
                if let safeAreaBottom { make.bottom.lessThanOrEqualTo(safeAreaBottom) }
                if followsKeyboard { make.bottom.lessThanOrEqualTo(keyboardLayoutGuide.snp.top) }
                make.width.equalTo(safeAreaLayoutGuide).priority(.low)
                make.centerX.equalTo(safeAreaLayoutGuide)
            }
        }

        private func apply() {
            let title: String, detail: String?, buttonTitle: String?, isLoading: Bool
            switch content {
            case let .loading(text, note):
                (title, detail, buttonTitle, isLoading) = (text, note, nil, true)
            case let .message(symbol, artwork, text, note, verb):
                (title, detail, buttonTitle, isLoading) = (text, note, verb, false)
                symbolView.image = artwork.flatMap { UIImage(named: "FileIcons/\($0)") }?.withRenderingMode(.alwaysOriginal)
                    ?? UIImage(systemName: symbol)
            }
            isLoading ? spinner.startAnimating() : spinner.stopAnimating()
            symbolView.isHidden = isLoading
            titleLabel.text = title
            detailLabel.text = detail
            detailLabel.isHidden = detail == nil
            button.configuration?.title = buttonTitle
            button.isHidden = buttonTitle == nil
            isAccessibilityElement = buttonTitle == nil
            accessibilityLabel = [title, detail].compactMap(\.self).joined(separator: ", ")
            accessibilityTraits = isLoading ? .updatesFrequently : .staticText
        }

        override public func updateConstraints() {
            super.updateConstraints()
            let guide = findViewController()?.view.safeAreaLayoutGuide
            layoutBand(safeAreaTop: guide?.snp.top, safeAreaBottom: guide?.snp.bottom)
        }
    }

    public extension UICollectionView {
        func showStatus(_ content: StatusView.Content?, action: (() -> Void)? = nil, followsKeyboard: Bool = false) {
            guard let content else {
                if backgroundView is StatusView { backgroundView = nil }
                return
            }
            let panel = backgroundView as? StatusView ?? StatusView(content: content, followsKeyboard: followsKeyboard)
            panel.action = action
            panel.content = content
            backgroundView = panel
        }
    }

    private extension UIView {
        func findViewController() -> UIViewController? {
            (next as? UIViewController) ?? (next as? UIView)?.findViewController()
        }
    }
#endif
