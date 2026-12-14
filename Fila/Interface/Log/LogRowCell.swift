import FilaBackendUI
import FilaLog
import SnapKit
import Then
import UIKit

final class LogRowCell: UICollectionViewCell {
    private let messageLabel = UILabel().then {
        $0.font = FilaUI.Font.monospacedBody
        $0.numberOfLines = 3
        $0.adjustsFontForContentSizeCategory = true
    }

    private let metaLabel = UILabel().then {
        $0.font = FilaUI.Font.monospacedFootnote
        $0.adjustsFontForContentSizeCategory = true
        $0.textColor = .secondaryLabel
        $0.numberOfLines = 0
    }

    private let separator = UIView().then {
        $0.backgroundColor = .separator
        $0.isUserInteractionEnabled = false
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let text = UIStackView(arrangedSubviews: [messageLabel, metaLabel]).then {
            $0.axis = .vertical; $0.alignment = .fill; $0.spacing = FilaUI.Spacing.compact
        }
        contentView.addSubview(text)
        contentView.addSubview(separator)
        text.snp.makeConstraints {
            $0.top.bottom.equalToSuperview().inset(FilaUI.Spacing.small)
            $0.leading.trailing.equalTo(contentView.safeAreaLayoutGuide).inset(FilaUI.Spacing.large)
        }
        separator.snp.makeConstraints {
            $0.leading.equalTo(text)
            $0.trailing.bottom.equalToSuperview()
            $0.height.equalTo(1 / traitCollection.displayScale)
        }
        backgroundConfiguration = .listPlainCell()
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    static func height() -> CGFloat {
        (FilaUI.Font.monospacedBody.lineHeight + FilaUI.Font.monospacedFootnote.lineHeight
            + FilaUI.Spacing.small * 2 + FilaUI.Spacing.compact).rounded(.up)
    }

    func show(_ record: FilaLog.Record) {
        let color: UIColor = switch record.level {
        case .verbose: .secondaryLabel
        case .info: .label
        case .warning: .systemOrange
        case .error: .systemRed
        }
        messageLabel.text = record.message
        messageLabel.textColor = color
        var metadata = [LogViewController.timeText(record.time), record.source.name]
        if record.level != .info { metadata.append(record.level.tag) }
        metaLabel.text = metadata.joined(separator: " · ")
        metaLabel.textColor = record.level >= .warning ? color.withAlphaComponent(0.8) : .tertiaryLabel
        var background = UIBackgroundConfiguration.listPlainCell()
        background.backgroundColor = record.level >= .warning ? color.withAlphaComponent(0.06) : .systemBackground
        backgroundConfiguration = background
        accessibilityLabel = LogViewController.exportLine(record)
    }
}
