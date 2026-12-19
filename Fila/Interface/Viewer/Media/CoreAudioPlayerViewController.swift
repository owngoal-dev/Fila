import AVFoundation
import FilaBackendUI
import FilaFormats
import FilaLog
import FilaProtocol
import SnapKit
import Then
import UIKit

/// `AVAudioPlayer` over the descriptor `filad` opened, for Core Audio (`.caf`)
/// containers that `AVPlayer` refuses to demux (`-11828` / `-11800`).
final class CoreAudioPlayerViewController: TabContentViewController {
    private let details: FileDetails
    private let file: DescriptorFile

    private var loadTask: Task<Void, Never>?
    private var playback: AVAudioPlayer?
    private var ticker: Timer?
    private var pendingStart: UUID?
    private var isSeeking = false

    private let artwork = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let currentLabel = UILabel()
    private let durationLabel = UILabel()
    private let slider = UISlider()
    private let playButton = UIButton(type: .system)
    private let content = UIStackView()

    private var fileName: String { URL(fileURLWithPath: details.path).lastPathComponent }

    init(details: FileDetails, file: DescriptorFile) {
        self.details = details
        self.file = file
        super.init(nibName: nil, bundle: nil)
        title = fileName
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        loadTask?.cancel()
        ticker?.invalidate()
        playback?.stop()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        configureViews()
        load()

        viewerContainer?.confirmReplacement = { [weak self] _, perform in
            self?.stop()
            perform()
        }
        viewerContainer?.refreshBarItems()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent || parent?.isMovingFromParent == true {
            stop()
        }
    }

    // MARK: - Loading

    private func load() {
        let file = self.file
        let limit = PreviewLimits.coreAudioByteCount
        loadTask = Task { [weak self] in
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try file.readAll(limit: limit)
                }.value
                guard !Task.isCancelled else { return }
                self?.start(with: data)
            } catch {
                guard !Task.isCancelled else { return }
                FilaLog.warning("core audio read failed: \(error)")
                self?.showFailure(error)
            }
        }
    }

    private func start(with data: Data) {
        guard isViewLoaded else { return }
        do {
            let player = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.caf.rawValue)
            player.delegate = self
            player.prepareToPlay()
            playback = player

            detailLabel.text = "CAF · " + FilePresentation.byteLabel(file.byteCount)
            slider.minimumValue = 0
            slider.maximumValue = Float(max(player.duration, 0))
            slider.isEnabled = player.duration > 0
            slider.value = 0
            playButton.isEnabled = true
            updateLabels()
            beginPlayback()
        } catch {
            FilaLog.warning("core audio decode failed: \(error)")
            showFailure(error)
        }
    }

    // MARK: - Playback

    private func beginPlayback() {
        let token = UUID()
        pendingStart = token
        AudioSessionActivation.activate { [weak self] in
            guard let self, pendingStart == token, let playback = self.playback else { return }
            pendingStart = nil
            if playback.duration > 0, playback.currentTime >= playback.duration {
                playback.currentTime = 0
            }
            if playback.play() {
                setPlaying(true)
                startTicking()
            } else {
                setPlaying(false)
            }
        }
    }

    @objc private func togglePlayback() {
        guard let playback else { return }
        if playback.isPlaying {
            pendingStart = nil
            playback.pause()
            ticker?.invalidate()
            ticker = nil
            setPlaying(false)
            return
        }
        beginPlayback()
    }

    private func setPlaying(_ isPlaying: Bool) {
        let symbol = isPlaying ? "pause.fill" : "play.fill"
        playButton.setImage(
            UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .semibold)),
            for: .normal,
        )
        playButton.accessibilityLabel = isPlaying
            ? String(localized: "Pause")
            : String(localized: "Play")
    }

    private func stop() {
        loadTask?.cancel()
        loadTask = nil
        pendingStart = nil
        ticker?.invalidate()
        ticker = nil
        playback?.stop()
        playback = nil
        setPlaying(false)
    }

    private func startTicking() {
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let playback = self.playback else { return }
                if !isSeeking, playback.duration > 0 {
                    slider.value = Float(playback.currentTime)
                }
                updateLabels()
            }
        }
    }

    private func updateLabels() {
        guard let playback else {
            currentLabel.text = timeText(0)
            durationLabel.text = timeText(0)
            return
        }
        currentLabel.text = timeText(playback.currentTime)
        durationLabel.text = timeText(playback.duration)
    }

    private func timeText(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let remainder = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, remainder)
            : String(format: "%d:%02d", minutes, remainder)
    }

    // MARK: - Seeking

    @objc private func seekBegan() {
        isSeeking = true
    }

    @objc private func sliderChanged() {
        guard let playback, playback.duration > 0 else { return }
        let position = min(max(TimeInterval(slider.value), 0), playback.duration)
        currentLabel.text = timeText(position)
        playback.currentTime = position
    }

    @objc private func seekEnded() {
        sliderChanged()
        isSeeking = false
    }

    // MARK: - Layout

    private func configureViews() {
        artwork.do {
            $0.image = UIImage(systemName: "waveform.circle.fill")
            $0.tintColor = .secondaryLabel
            $0.contentMode = .scaleAspectFit
            $0.isAccessibilityElement = false
        }

        titleLabel.do {
            $0.text = fileName
            $0.font = .preferredFont(forTextStyle: .headline)
            $0.adjustsFontForContentSizeCategory = true
            $0.textAlignment = .center
            $0.numberOfLines = 2
        }

        detailLabel.do {
            $0.font = .preferredFont(forTextStyle: .subheadline)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.textAlignment = .center
            $0.text = "CAF · " + FilePresentation.byteLabel(file.byteCount)
        }

        let timeFont = UIFontMetrics(forTextStyle: .caption1)
            .scaledFont(for: .monospacedDigitSystemFont(ofSize: 12, weight: .regular))
        for label in [currentLabel, durationLabel] {
            label.do {
                $0.font = timeFont
                $0.adjustsFontForContentSizeCategory = true
                $0.textColor = .secondaryLabel
                $0.text = timeText(0)
                $0.setContentHuggingPriority(.required, for: .horizontal)
                $0.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
        }

        slider.do {
            $0.isEnabled = false
            $0.accessibilityLabel = String(localized: "Playback Progress")
            $0.addTarget(self, action: #selector(seekBegan), for: .touchDown)
            $0.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
            $0.addTarget(self, action: #selector(seekEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        }

        playButton.do {
            $0.tintColor = .label
            $0.isEnabled = false
            $0.addTarget(self, action: #selector(togglePlayback), for: .touchUpInside)
        }
        setPlaying(false)

        let times = UIStackView(arrangedSubviews: [currentLabel, slider, durationLabel]).then {
            $0.axis = .horizontal
            $0.spacing = 10
            $0.alignment = .center
        }

        let buttonRow = UIView()
        buttonRow.addSubview(playButton)
        playButton.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.size.equalTo(72)
        }
        buttonRow.snp.makeConstraints { make in
            make.height.equalTo(72)
        }

        content.do {
            $0.axis = .vertical
            $0.spacing = 14
            $0.alignment = .fill
            for subview in [artwork, titleLabel, detailLabel, times, buttonRow] {
                $0.addArrangedSubview(subview)
            }
        }
        artwork.snp.makeConstraints { make in
            make.height.equalTo(96)
        }

        view.addSubview(content)
        content.snp.makeConstraints { make in
            make.centerY.equalTo(view.safeAreaLayoutGuide).priority(.high)
            make.top.greaterThanOrEqualTo(view.safeAreaLayoutGuide).inset(FilaUI.Spacing.large)
            make.bottom.lessThanOrEqualTo(view.safeAreaLayoutGuide).inset(FilaUI.Spacing.large)
            make.leading.trailing.equalTo(view.safeAreaLayoutGuide).inset(28)
        }
    }

    private func showFailure(_ error: Error) {
        stop()
        content.isHidden = true
        let status = StatusView(content: .message(
            symbol: "exclamationmark.triangle",
            title: String(localized: "Unable to Play This File"),
            detail: FailureMessage.text(for: error),
        ))
        view.addSubview(status)
        status.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
    }
}

extension CoreAudioPlayerViewController: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_: AVAudioPlayer, successfully _: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            ticker?.invalidate()
            ticker = nil
            slider.value = 0
            updateLabels()
            setPlaying(false)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_: AVAudioPlayer, error _: Error?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            ticker?.invalidate()
            ticker = nil
            setPlaying(false)
        }
    }
}
