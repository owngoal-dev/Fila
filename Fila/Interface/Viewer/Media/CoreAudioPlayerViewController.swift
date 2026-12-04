import AVFoundation
import FilaBackendUI
import FilaClient
import FilaLog
import FilaProtocol
import SnapKit
import UIKit

/// `AVAudioPlayer` over the descriptor `filad` opened, for the Core Audio
/// containers `AVPlayer` will not play.
///
/// CAF is the one audio container in `FileFormat`'s list that `AVPlayer` does
/// not demux: `AVFileType.caf` is a file type constant, not a promise that the
/// playback pipeline understands the container, and a CAF holding lpcm, IMA4,
/// a-law or multichannel float samples fails `AVPlayerItem` with
/// `-11828`/`-11800` before the first frame. `AVAudioPlayer` decodes through
/// Core Audio instead and takes every codec the system's AudioToolbox can
/// read, so audio in this container is read into memory and handed to it as
/// `Data`.
///
/// The cost is `AVPlayerViewController`'s free progress bar, AirPlay picker and
/// routing button: what is here is the control a person needs to listen, and
/// Now Playing on the lock screen is not published — `AudioNowPlayingSession`
/// speaks `AVPlayer` and nothing else.
final class CoreAudioPlayerViewController: TabContentViewController {
    private let details: FileDetails
    private let file: DescriptorFile

    private var playback: AVAudioPlayer?
    private var ticker: Timer?
    /// Set while the slider is held: the ticker must not fight the thumb.
    private var isSeeking = false

    private let artwork = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let currentLabel = UILabel()
    private let durationLabel = UILabel()
    private let slider = UISlider()
    private let playButton = UIButton(type: .system)
    /// Everything above, so a failure page can replace it whole.
    private let content = UIStackView()

    private var container: ViewerContainerViewController? {
        parent as? ViewerContainerViewController
    }

    private var fileName: String {
        URL(fileURLWithPath: details.path).lastPathComponent
    }

    init(details: FileDetails, file: DescriptorFile) {
        self.details = details
        self.file = file
        super.init(nibName: nil, bundle: nil)
        title = fileName
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        ticker?.invalidate()
        playback?.stop()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        configureViews()
        load()

        container?.confirmReplacement = { [weak self] _, perform in
            self?.stop()
            perform()
        }
        container?.refreshBarItems()
    }

    // MARK: - Reading the file

    /// Reading is a `pread` loop over a descriptor that can be megabytes: it
    /// runs off the main actor, and only the player is built here.
    private func load() {
        let file = self.file
        let limit = ViewerLimits.coreAudioByteCount
        // Only the descriptor crosses into the worker: the screen stays on the
        // main actor, and the read never holds it while a 512 MB file comes off
        // the daemon.
        Task { [weak self] in
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try file.readAll(limit: limit)
                }.value
                self?.start(with: data)
            } catch {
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
            slider.maximumValue = Float(max(player.duration, 1))
            slider.value = 0
            updateLabels()

            AudioSessionActivation.activate { [weak self] in
                guard let self, let playback = self.playback else { return }
                playback.play()
                setPlaying(true)
            }
            startTicking()
        } catch {
            // A CAF whose samples no AudioToolbox codec here can read: the
            // container is fine and the payload is not, which is a different
            // sentence from "the app cannot open this".
            FilaLog.warning("core audio decode failed: \(error)")
            showFailure(error)
        }
    }

    // MARK: - Playback

    @objc private func togglePlayback() {
        guard let playback else { return }
        if playback.isPlaying {
            playback.pause()
            setPlaying(false)
            return
        }
        // Activate before playing, as `MediaPlayerViewController` does: the
        // session call is a round trip and must not run on the main thread.
        AudioSessionActivation.activate { [weak self] in
            guard let self, let playback = self.playback else { return }
            if playback.currentTime >= playback.duration {
                playback.currentTime = 0
            }
            playback.play()
            setPlaying(true)
        }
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
                if !self.isSeeking, playback.duration > 0 {
                    self.slider.value = Float(playback.currentTime)
                }
                self.updateLabels()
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
        guard let playback else { return }
        currentLabel.text = timeText(TimeInterval(slider.value))
        // Scrubbing audibly: move the payload with the thumb, not on release,
        // so the position the slider shows is the position that is heard.
        playback.currentTime = TimeInterval(slider.value)
    }

    @objc private func seekEnded() {
        sliderChanged()
        isSeeking = false
    }

    // MARK: - The screen

    private func configureViews() {
        artwork.image = UIImage(systemName: "waveform.circle.fill")
        artwork.tintColor = .secondaryLabel
        artwork.contentMode = .scaleAspectFit

        titleLabel.text = fileName
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2

        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .center
        detailLabel.text = "CAF · " + FilePresentation.byteLabel(file.byteCount)

        for label in [currentLabel, durationLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            label.textColor = .secondaryLabel
            label.text = timeText(0)
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        slider.addTarget(self, action: #selector(seekBegan), for: .touchDown)
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(seekEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        playButton.tintColor = .label
        playButton.addTarget(self, action: #selector(togglePlayback), for: .touchUpInside)
        setPlaying(false)

        let times = UIStackView(arrangedSubviews: [currentLabel, slider, durationLabel])
        times.axis = .horizontal
        times.spacing = 10
        times.alignment = .center

        let buttonRow = UIView()
        buttonRow.addSubview(playButton)
        playButton.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.width.height.equalTo(72)
        }
        buttonRow.snp.makeConstraints { make in
            make.height.equalTo(72)
        }

        content.axis = .vertical
        content.spacing = 14
        content.alignment = .fill
        for subview in [artwork, titleLabel, detailLabel, times, buttonRow] {
            content.addArrangedSubview(subview)
        }
        artwork.snp.makeConstraints { make in
            make.height.equalTo(96)
        }

        view.addSubview(content)
        content.snp.makeConstraints { make in
            make.centerY.equalToSuperview()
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
    func audioPlayerDidFinishPlaying(_: AVAudioPlayer, successfully _: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            ticker?.invalidate()
            ticker = nil
            slider.value = 0
            updateLabels()
            setPlaying(false)
        }
    }

    func audioPlayerDecodeErrorDidOccur(_: AVAudioPlayer, error _: Error?) {
        Task { @MainActor [weak self] in
            self?.setPlaying(false)
        }
    }
}
