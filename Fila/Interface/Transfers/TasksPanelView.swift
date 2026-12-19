import Combine
import FilaBackendUI
import FilaProtocol
import SnapKit
import Then
import UIKit

/// Compact non-blocking floating panel displaying active background tasks above the bottom toolbar.
/// Tapping opens the full Tasks sheet without interrupting file browsing.
final class TasksPanelView: UIControl {
    var onTap: (() -> Void)?
    var onVisibilityChange: ((Bool) -> Void)?

    private let operations: OperationCenter
    private var observation: AnyCancellable?
    private var revealWork: DispatchWorkItem?
    private var isPanelVisible = false
    private var suppressVisibility = false

    private let card = UIView()
    private let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let symbolView = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let countBadgeContainer = UIView()
    private let countBadge = UILabel()
    private let percentageLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let chevronView = UIImageView()
    private let progressView = UIProgressView(progressViewStyle: .bar)

    private static let revealDelay: TimeInterval = 0.25
    private static let cardCornerRadius: CGFloat = 16

    init(operations: OperationCenter) {
        self.operations = operations
        super.init(frame: .zero)
        build()
        isHidden = true
        alpha = 0
        observation = operations.$operations
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    convenience init() {
        self.init(operations: FileSession.shared.operations)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    func setSuppressed(_ suppressed: Bool) {
        guard suppressVisibility != suppressed else { return }
        suppressVisibility = suppressed
        refresh()
    }

    override var isHighlighted: Bool {
        didSet {
            guard oldValue != isHighlighted else { return }
            let transform = isHighlighted ? CGAffineTransform(scaleX: 0.98, y: 0.98) : .identity
            let targetAlpha: CGFloat = isHighlighted ? 0.88 : 1
            if UIAccessibility.isReduceMotionEnabled {
                card.transform = transform
                card.alpha = targetAlpha
            } else {
                UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.card.transform = transform
                    self.card.alpha = targetAlpha
                }
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        countBadgeContainer.layer.cornerRadius = countBadgeContainer.bounds.height / 2
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.hasDifferentColorAppearance(comparedTo: traitCollection) == true {
            updateBorderColor()
        }
    }

    private func build() {
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = String(localized: "Opens Tasks")

        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.14
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 4)

        card.do {
            $0.layer.cornerRadius = Self.cardCornerRadius
            $0.layer.cornerCurve = .continuous
            $0.layer.borderWidth = 0.5
            $0.clipsToBounds = true
            $0.isUserInteractionEnabled = false
        }
        updateBorderColor()

        addSubview(card)
        card.snp.makeConstraints { $0.edges.equalToSuperview() }

        card.addSubview(material)
        material.snp.makeConstraints { $0.edges.equalToSuperview() }

        symbolView.do {
            $0.contentMode = .scaleAspectFit
            $0.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)
            $0.isAccessibilityElement = false
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        titleLabel.do {
            $0.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .semibold))
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .label
            $0.lineBreakMode = .byTruncatingTail
            $0.numberOfLines = 1
            $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        detailLabel.do {
            $0.font = .preferredFont(forTextStyle: .caption1)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.lineBreakMode = .byTruncatingMiddle
            $0.numberOfLines = 1
            $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        countBadgeContainer.do {
            $0.backgroundColor = .tertiarySystemFill
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        countBadge.do {
            $0.font = FilaUI.Font.monospacedFootnote
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.textAlignment = .center
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        countBadgeContainer.addSubview(countBadge)
        countBadge.snp.makeConstraints {
            $0.leading.trailing.equalToSuperview().inset(6)
            $0.top.bottom.equalToSuperview().inset(1)
        }
        percentageLabel.do {
            $0.font = FilaUI.Font.monospacedFootnote
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.textAlignment = .right
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        spinner.do {
            $0.hidesWhenStopped = true
            $0.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
            $0.isAccessibilityElement = false
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        chevronView.do {
            $0.image = UIImage(systemName: "chevron.up")
            $0.tintColor = .tertiaryLabel
            $0.contentMode = .scaleAspectFit
            $0.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1, scale: .small)
            $0.isAccessibilityElement = false
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        progressView.do {
            $0.trackTintColor = .clear
            $0.isAccessibilityElement = false
        }

        let textStack = UIStackView(arrangedSubviews: [titleLabel, detailLabel]).then {
            $0.axis = .vertical
            $0.spacing = 2
            $0.alignment = .fill
        }
        let trailingStack = UIStackView(arrangedSubviews: [countBadgeContainer, percentageLabel, spinner, chevronView]).then {
            $0.axis = .horizontal
            $0.alignment = .center
            $0.spacing = FilaUI.Spacing.small
        }
        let row = UIStackView(arrangedSubviews: [symbolView, textStack, trailingStack]).then {
            $0.axis = .horizontal
            $0.alignment = .center
            $0.spacing = FilaUI.Spacing.medium
        }

        card.addSubview(row)
        card.addSubview(progressView)

        symbolView.snp.makeConstraints { $0.size.equalTo(24) }
        countBadgeContainer.snp.makeConstraints {
            $0.width.greaterThanOrEqualTo(22)
            $0.height.greaterThanOrEqualTo(18)
        }
        row.snp.makeConstraints {
            $0.leading.trailing.equalToSuperview().inset(14)
            $0.top.equalToSuperview().inset(10)
            $0.bottom.equalToSuperview().inset(11)
        }
        progressView.snp.makeConstraints {
            $0.leading.trailing.bottom.equalToSuperview()
            $0.height.equalTo(2.5)
        }

        addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)
    }

    private func updateBorderColor() {
        card.layer.borderColor = UIColor.separator.withAlphaComponent(0.35).resolvedColor(with: traitCollection).cgColor
    }

    private func refresh() {
        let active = operations.operations.filter { $0.isRunning && !$0.kind.isInstant }
        guard !suppressVisibility, let primary = active.first else {
            cancelPendingReveal()
            setPanelVisible(false)
            return
        }

        configure(primary: primary, totalCount: active.count)
        if !isPanelVisible {
            scheduleReveal()
        }
    }

    private func configure(primary: OperationCenter.Operation, totalCount: Int) {
        symbolView.image = UIImage(systemName: primary.kind.symbol)
        symbolView.tintColor = tintColor
        titleLabel.text = primary.title

        let metrics = Self.metrics(for: primary.progress)
        let subject = Self.subject(for: primary)
        let detail: String
        if let metrics, !subject.isEmpty {
            detail = "\(metrics) · \(subject)"
        } else if let metrics {
            detail = metrics
        } else if !subject.isEmpty {
            detail = subject
        } else {
            detail = String(localized: "Preparing…")
        }
        detailLabel.text = detail

        countBadgeContainer.isHidden = totalCount <= 1
        countBadge.text = totalCount > 1 ? "\(totalCount)" : nil

        if let fraction = primary.progress?.fraction {
            percentageLabel.isHidden = false
            percentageLabel.text = fraction.formatted(.percent.precision(.fractionLength(0)))
            spinner.stopAnimating()
            progressView.isHidden = false
            progressView.setProgress(Float(fraction), animated: !UIAccessibility.isReduceMotionEnabled)
        } else {
            percentageLabel.isHidden = true
            percentageLabel.text = nil
            spinner.startAnimating()
            progressView.isHidden = true
            progressView.progress = 0
        }

        var parts = [primary.title]
        if totalCount > 1 { parts.append(String(localized: "\(totalCount) in progress")) }
        if let percent = percentageLabel.text { parts.append(percent) }
        parts.append(detail)
        accessibilityLabel = parts.joined(separator: ", ")
    }

    private func scheduleReveal() {
        guard revealWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            revealWork = nil
            let active = operations.operations.contains { $0.isRunning && !$0.kind.isInstant }
            guard !suppressVisibility, active else { return }
            TaskNotifications.shared.requestAuthorizationIfNeeded()
            setPanelVisible(true)
        }
        revealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealDelay, execute: work)
    }

    private func cancelPendingReveal() {
        revealWork?.cancel()
        revealWork = nil
    }

    private func setPanelVisible(_ visible: Bool) {
        guard isPanelVisible != visible else { return }
        isPanelVisible = visible
        isUserInteractionEnabled = visible
        onVisibilityChange?(visible)

        if visible {
            isHidden = false
            if UIAccessibility.isReduceMotionEnabled {
                alpha = 1
                transform = .identity
            } else {
                alpha = 0
                transform = CGAffineTransform(translationX: 0, y: 12)
                UIView.animate(
                    withDuration: 0.28,
                    delay: 0,
                    usingSpringWithDamping: 0.88,
                    initialSpringVelocity: 0,
                    options: [.beginFromCurrentState, .allowUserInteraction],
                ) {
                    self.alpha = 1
                    self.transform = .identity
                }
            }
        } else {
            if UIAccessibility.isReduceMotionEnabled {
                alpha = 0
                transform = .identity
                isHidden = true
            } else {
                UIView.animate(
                    withDuration: 0.2,
                    delay: 0,
                    options: [.beginFromCurrentState, .curveEaseIn, .allowUserInteraction],
                    animations: {
                        self.alpha = 0
                        self.transform = CGAffineTransform(translationX: 0, y: 8)
                    },
                    completion: { _ in
                        if !self.isPanelVisible {
                            self.isHidden = true
                            self.transform = .identity
                        }
                    },
                )
            }
        }
    }

    private static func subject(for operation: OperationCenter.Operation) -> String {
        if let current = operation.progress?.currentPath, !current.isEmpty {
            let name = (current as NSString).lastPathComponent
            if !name.isEmpty, name != "/" { return name }
        }
        return operation.shortSubtitle
    }

    private static func metrics(for progress: JobProgress?) -> String? {
        guard let progress else { return nil }
        if progress.bytesTotal > 0 {
            return FilePresentation.byteLabel(progress.bytesDone) + " / " + FilePresentation.byteLabel(progress.bytesTotal)
        }
        if progress.itemsTotal > 0 {
            return "\(progress.itemsDone) / \(progress.itemsTotal)"
        }
        if progress.bytesDone > 0 {
            return FilePresentation.byteLabel(progress.bytesDone)
        }
        if progress.itemsDone > 0 {
            return String(localized: "\(progress.itemsDone) items")
        }
        return nil
    }
}
