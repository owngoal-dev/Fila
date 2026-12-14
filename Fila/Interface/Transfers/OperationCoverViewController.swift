import AlertController
import Combine
import FilaBackendUI
import FilaProtocol
import SnapKit
import Then
import UIKit

final class OperationCoverViewController: UIViewController {
    struct Source {
        struct Snapshot {
            var title: String
            var subtitle: String
            var progress: JobProgress?
            var isCancellable: Bool
        }

        let snapshot: @MainActor () -> Snapshot?
        let changes: AnyPublisher<Void, Never>
        let cancel: @MainActor () -> Void

        @MainActor
        static func operation(_ id: UUID, in center: OperationCenter) -> Source {
            let running = { center.operations.first { $0.id == id && $0.isRunning } }
            return Source(
                snapshot: { running().map { Snapshot(title: $0.title, subtitle: $0.subtitle, progress: $0.progress, isCancellable: $0.isCancellable) } },
                changes: center.$operations.map { _ in }.eraseToAnyPublisher(),
                cancel: {
                    guard let operation = running(), operation.isCancellable else { return }
                    center.cancel(operation)
                },
            )
        }
    }

    private let source: Source
    private var observation: AnyCancellable?
    private var isClosing = false
    private var onDismiss: (() -> Void)?
    private var progressAnimation: (from: Float, to: Float, started: CFTimeInterval, link: CADisplayLink)?

    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let bar = UIProgressView(progressViewStyle: .default)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let separator = UIView()
    private var separatorHeight: Constraint?
    private let countLabel = UILabel()
    private let cancelButton = UIButton(type: .system)

    static func present(
        _ source: Source,
        from presenter: UIViewController,
        shown: @escaping () -> Void = {},
        dismissed: @escaping () -> Void = {},
    ) {
        Task { @MainActor [weak presenter] in
            try? await Task.sleep(nanoseconds: UInt64(StatusView.revealDelay * 1_000_000_000))
            guard let presenter, presenter.viewIfLoaded?.window != nil,
                  presenter.presentedViewController == nil, !presenter.isBeingDismissed,
                  source.snapshot() != nil else { return }
            let content = OperationCoverViewController(source: source)
            content.onDismiss = dismissed
            let alert = AlertViewController(contentViewController: content)
            presenter.present(alert, animated: true) { content.update() }
            if alert.presentingViewController != nil { shown() }
        }
    }

    private init(source: Source) {
        self.source = source
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        build()
        update()
        observation = source.changes.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.update() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        update()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        observation = nil
        stopProgressAnimation()
        let dismissed = onDismiss
        onDismiss = nil
        dismissed?()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            cancelButton.setNeedsUpdateConfiguration()
        }
        if previousTraitCollection?.displayScale != traitCollection.displayScale {
            separatorHeight?.update(offset: 1 / max(traitCollection.displayScale, 1))
        }
    }

    private func build() {
        view.backgroundColor = AlertControllerConfiguration.backgroundColor.withAlphaComponent(0.5)
        let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        view.addSubview(material)
        material.snp.makeConstraints { $0.edges.equalToSuperview() }

        let artwork = UIImageView(image: AlertControllerConfiguration.alertImage).then {
            $0.contentMode = .scaleAspectFill
            $0.layer.cornerRadius = 12
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
            $0.isAccessibilityElement = false
        }
        artwork.snp.makeConstraints { $0.size.equalTo(64) }

        let bodySemibold: () -> UIFont = {
            UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        }
        for label in [titleLabel, subtitleLabel, countLabel] {
            label.do {
                $0.font = .preferredFont(forTextStyle: .footnote)
                $0.adjustsFontForContentSizeCategory = true
                $0.textAlignment = .center
                $0.textColor = .secondaryLabel
                $0.numberOfLines = 0
                $0.setContentCompressionResistancePriority(.required, for: .vertical)
            }
        }
        titleLabel.font = bodySemibold()
        titleLabel.textColor = .label
        subtitleLabel.textColor = .label
        subtitleLabel.numberOfLines = 2
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        spinner.hidesWhenStopped = true
        bar.progressTintColor = AlertControllerConfiguration.accentColor

        let gauge = UIView()
        gauge.addSubview(bar)
        gauge.addSubview(spinner)
        gauge.snp.makeConstraints { $0.height.equalTo(24) }
        bar.snp.makeConstraints { $0.leading.trailing.centerY.equalToSuperview() }
        spinner.snp.makeConstraints { $0.center.equalToSuperview() }

        separator.backgroundColor = AlertControllerConfiguration.separatorColor
        separator.snp.makeConstraints { separatorHeight = $0.height.equalTo(1 / max(traitCollection.displayScale, 1)).constraint }

        cancelButton.do {
            $0.configuration = UIButton.Configuration.plain().with {
                $0.title = String(localized: "Cancel")
                $0.baseForegroundColor = AlertControllerConfiguration.accentForegroundColor
                $0.background.backgroundColor = AlertControllerConfiguration.accentColor
                $0.background.cornerRadius = 12
                $0.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
                $0.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                    var outgoing = incoming
                    outgoing.font = bodySemibold()
                    return outgoing
                }
            }
            $0.configurationUpdateHandler = { $0.alpha = $0.isEnabled ? 1 : 0.4 }
            $0.titleLabel?.numberOfLines = 0
            $0.titleLabel?.adjustsFontForContentSizeCategory = true
            $0.setContentCompressionResistancePriority(.required, for: .vertical)
            $0.addAction(UIAction { [weak self] _ in
                guard let self, source.snapshot()?.isCancellable == true else { return }
                source.cancel()
                close()
            }, for: .touchUpInside)
        }
        cancelButton.snp.makeConstraints { $0.height.greaterThanOrEqualTo(FilaUI.minimumTapTarget) }

        let stack = UIStackView(arrangedSubviews: [artwork, titleLabel, subtitleLabel, separator, gauge, countLabel, cancelButton]).then {
            $0.axis = .vertical
            $0.alignment = .center
            $0.spacing = 16
            $0.setCustomSpacing(8, after: gauge)
        }
        let scroll = UIScrollView()
        view.addSubview(scroll)
        scroll.snp.makeConstraints { $0.edges.equalToSuperview() }
        scroll.addSubview(stack)
        stack.snp.makeConstraints {
            $0.edges.equalTo(scroll.contentLayoutGuide).inset(16)
            $0.width.equalTo(scroll.frameLayoutGuide).offset(-32)
        }
        view.snp.makeConstraints { $0.height.equalTo(stack).offset(32).priority(.high) }
        for child in stack.arrangedSubviews where child !== artwork {
            child.snp.makeConstraints { $0.width.equalTo(stack) }
        }
    }

    private func update() {
        guard !isClosing else { return }
        guard let snapshot = source.snapshot() else {
            if parent?.presentingViewController != nil, parent?.isBeingPresented == false { close() }
            return
        }
        titleLabel.text = snapshot.title
        let current = snapshot.progress.map { ($0.currentPath as NSString).lastPathComponent } ?? ""
        let description = current.isEmpty ? snapshot.subtitle : current
        subtitleLabel.text = description.isEmpty ? String(localized: "Preparing…") : description
        if let fraction = snapshot.progress?.fraction {
            updateProgress(Float(fraction))
            bar.isHidden = false
            spinner.stopAnimating()
        } else {
            stopProgressAnimation()
            bar.isHidden = true
            spinner.startAnimating()
        }
        separator.isHidden = bar.isHidden
        countLabel.text = snapshot.progress.map(Self.count(for:))
        countLabel.isHidden = countLabel.text?.isEmpty != false
        cancelButton.isEnabled = snapshot.isCancellable
    }

    private func close() {
        guard !isClosing, let alert = parent else { return }
        isClosing = true
        observation = nil
        stopProgressAnimation()
        cancelButton.isEnabled = false
        alert.dismiss(animated: true)
    }

    private func updateProgress(_ target: Float) {
        let previousTarget = progressAnimation?.to ?? bar.progress
        guard target > 0, target >= previousTarget, !bar.isHidden,
              view.window != nil, !UIAccessibility.isReduceMotionEnabled
        else {
            stopProgressAnimation()
            bar.setProgress(target, animated: false)
            return
        }
        guard target != previousTarget else { return }
        progressAnimation?.link.invalidate()
        let link = CADisplayLink(target: ProgressTick(owner: self), selector: #selector(ProgressTick.advance(_:)))
        progressAnimation = (bar.progress, target, CACurrentMediaTime(), link)
        link.add(to: .main, forMode: .common)
    }

    private func advanceProgress(_ link: CADisplayLink) {
        guard let animation = progressAnimation else { return }
        let elapsed = max(0, link.timestamp - animation.started)
        guard elapsed < 0.35, view.window != nil, !UIAccessibility.isReduceMotionEnabled else {
            stopProgressAnimation()
            return
        }
        // Damped spring step response (zeta = 0.9, omega = 24).
        let damping = 0.9, frequency = 24.0
        let root = sqrt(1 - damping * damping)
        let phase = frequency * root * elapsed
        let response = 1 - exp(-damping * frequency * elapsed) * (cos(phase) + damping / root * sin(phase))
        let fraction = Float(min(1, max(0, response)))
        bar.setProgress(animation.from + (animation.to - animation.from) * fraction, animated: false)
    }

    private func stopProgressAnimation() {
        guard let animation = progressAnimation else { return }
        animation.link.invalidate()
        progressAnimation = nil
        bar.setProgress(animation.to, animated: false)
    }

    /// Weak proxy so CADisplayLink never retains the card.
    @MainActor
    private final class ProgressTick: NSObject {
        private weak var owner: OperationCoverViewController?
        init(owner: OperationCoverViewController) { self.owner = owner }
        @objc func advance(_ link: CADisplayLink) {
            guard let owner else { link.invalidate(); return }
            owner.advanceProgress(link)
        }
    }

    private static func count(for progress: JobProgress) -> String {
        var parts: [String] = []
        if progress.itemsTotal > 0 {
            parts.append(String(format: String(localized: "%lld of %lld"), progress.itemsDone, progress.itemsTotal))
        }
        if progress.bytesTotal > 0 {
            parts.append(String(format: String(localized: "%@ of %@"), FilePresentation.byteLabel(progress.bytesDone), FilePresentation.byteLabel(progress.bytesTotal)))
        } else if progress.bytesDone > 0 {
            parts.append(FilePresentation.byteLabel(progress.bytesDone))
        }
        return parts.joined(separator: " · ")
    }
}
