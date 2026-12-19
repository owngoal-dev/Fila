import FilaBackendUI
import FilaProtocol
import SnapKit
import Then
import UIKit

final class TransferCell: UICollectionViewListCell {
    var onCancel: (() -> Void)?
    var onUndo: (() -> Void)?

    private let symbolView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let detailLabel = UILabel()
    private let amountLabel = UILabel()
    private let percentageLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let progressStack = UIStackView()
    private var leadingInset: Constraint?
    private var trailingInset: Constraint?
    private let actionButton = UIButton(type: .system)
    private var actionKind: ActionKind = .none
    private var actionTitle: String?

    private enum ActionKind: Equatable { case none, cancel, undo }

    override func prepareForReuse() {
        super.prepareForReuse()
        onCancel = nil
        onUndo = nil
        actionKind = .none
        actionTitle = nil
        actionButton.isHidden = true
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        build()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    private func build() {
        symbolView.do {
            $0.contentMode = .center
            $0.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title3)
            $0.isAccessibilityElement = false
        }
        titleLabel.do {
            $0.font = .preferredFont(forTextStyle: .headline)
            $0.lineBreakMode = .byTruncatingMiddle
            $0.numberOfLines = 0
        }
        subtitleLabel.do {
            $0.font = .preferredFont(forTextStyle: .subheadline)
            $0.textColor = .secondaryLabel
            $0.lineBreakMode = .byTruncatingMiddle
        }
        for label in [detailLabel, amountLabel, percentageLabel] {
            label.font = .preferredFont(forTextStyle: .footnote)
            label.textColor = .secondaryLabel
            label.lineBreakMode = .byTruncatingMiddle
        }
        detailLabel.numberOfLines = 0
        percentageLabel.do {
            $0.font = FilaUI.Font.monospacedFootnote
            $0.textAlignment = .right
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        for label in [titleLabel, subtitleLabel, detailLabel, amountLabel, percentageLabel] {
            label.adjustsFontForContentSizeCategory = true
        }
        actionButton.do {
            $0.configuration = UIButton.Configuration.gray().with {
                $0.cornerStyle = .capsule
                $0.buttonSize = .small
                $0.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
            }
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
            $0.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                switch actionKind {
                case .cancel: onCancel?()
                case .undo: onUndo?()
                case .none: break
                }
            }, for: .touchUpInside)
            $0.isHidden = true
        }
        let header = UIStackView(arrangedSubviews: [titleLabel, actionButton]).then {
            $0.axis = .horizontal; $0.alignment = .center; $0.spacing = FilaUI.Spacing.small
        }
        let numbers = UIStackView(arrangedSubviews: [spinner, amountLabel, percentageLabel]).then {
            $0.axis = .horizontal; $0.alignment = .center; $0.spacing = FilaUI.Spacing.small
        }
        progressStack.do {
            $0.axis = .vertical; $0.spacing = FilaUI.Spacing.small
            $0.addArrangedSubview(progressView); $0.addArrangedSubview(numbers)
        }
        let text = UIStackView(arrangedSubviews: [header, subtitleLabel, progressStack, detailLabel]).then {
            $0.axis = .vertical; $0.spacing = FilaUI.Spacing.compact
            $0.setCustomSpacing(FilaUI.Spacing.medium, after: subtitleLabel)
        }
        contentView.addSubview(symbolView)
        contentView.addSubview(text)
        symbolView.snp.makeConstraints {
            leadingInset = $0.leading.equalTo(contentView.safeAreaLayoutGuide).offset(FilaUI.Spacing.large).constraint
            $0.top.equalTo(text)
            $0.size.equalTo(FilaUI.IconSize.file)
        }
        text.snp.makeConstraints {
            $0.leading.equalTo(symbolView.snp.trailing).offset(FilaUI.Spacing.medium)
            trailingInset = $0.trailing.equalTo(contentView.safeAreaLayoutGuide).offset(-FilaUI.Spacing.large).constraint
            $0.top.bottom.equalToSuperview().inset(FilaUI.Spacing.medium)
        }
        separatorLayoutGuide.snp.makeConstraints { $0.leading.equalTo(text) }
        spinner.setContentHuggingPriority(.required, for: .horizontal)
        spinner.isAccessibilityElement = false
        progressView.isAccessibilityElement = false
    }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        let inset = listContentHorizontalInset()
        leadingInset?.update(offset: inset)
        trailingInset?.update(offset: -inset)
    }

    func configure(_ operation: OperationCenter.Operation) {
        symbolView.image = UIImage(systemName: operation.kind.symbol)
        symbolView.tintColor = operation.isRunning ? tintColor : .secondaryLabel
        titleLabel.text = operation.succeeded ? operation.kind.completionTitle : operation.title
        subtitleLabel.text = operation.subtitle
        subtitleLabel.isHidden = operation.subtitle.isEmpty
        subtitleLabel.numberOfLines = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 0 : 1

        progressStack.isHidden = !operation.isRunning
        detailLabel.isHidden = true
        detailLabel.text = nil
        spinner.stopAnimating()

        switch operation.state {
        case let .running(progress):
            let fraction = progress?.fraction
            progressView.isHidden = fraction == nil
            progressView.progress = Float(fraction ?? 0)
            percentageLabel.isHidden = fraction == nil
            percentageLabel.text = fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) }
            spinner.isHidden = fraction != nil
            if fraction == nil { spinner.startAnimating() }
            amountLabel.text = Self.workingAmount(progress)
        case let .finished(failure):
            if let real = operation.failure {
                setDetail(FailureText.summary(for: real), color: .systemRed)
            } else if failure.code == .cancelled {
                titleLabel.text = String(localized: "Cancelled")
            }
        case .interrupted:
            setDetail(String(localized: "Stopped when Fila closed. Check for incomplete files."), color: .systemOrange)
        }

        let desiredKind: ActionKind
        let desiredTitle: String?
        let desiredColor: UIColor?
        if operation.isCancellable {
            desiredKind = .cancel
            desiredTitle = String(localized: "Cancel")
            desiredColor = .secondaryLabel
        } else if let undo = operation.undo {
            desiredKind = .undo
            desiredTitle = undo.title
            desiredColor = tintColor
        } else {
            desiredKind = .none
            desiredTitle = nil
            desiredColor = nil
        }
        if desiredKind != actionKind || desiredTitle != actionTitle {
            actionKind = desiredKind
            actionTitle = desiredTitle
            if let desiredTitle, let desiredColor {
                actionButton.configuration?.title = desiredTitle
                actionButton.configuration?.baseForegroundColor = desiredColor
                actionButton.isHidden = false
            } else {
                actionButton.isHidden = true
            }
        }
    }

    private func setDetail(_ text: String, color: UIColor) {
        detailLabel.text = text
        detailLabel.textColor = color
        detailLabel.isHidden = false
    }

    private static func workingAmount(_ progress: JobProgress?) -> String {
        guard let progress else { return String(localized: "Preparing…") }
        if progress.bytesTotal > 0 {
            return FilePresentation.byteLabel(progress.bytesDone) + " / " + FilePresentation.byteLabel(progress.bytesTotal)
        }
        if progress.itemsTotal > 0 { return "\(progress.itemsDone) / \(progress.itemsTotal)" }
        if progress.bytesDone > 0 { return FilePresentation.byteLabel(progress.bytesDone) }
        if progress.itemsDone > 0 { return String(localized: "\(progress.itemsDone) items") }
        return String(localized: "Preparing…")
    }
}
