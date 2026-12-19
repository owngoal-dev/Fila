import AVFoundation
import AVKit
import FilaBackendUI
import FilaMedia
import FilaProtocol
import SnapKit
import UIKit

final class MediaPlayerViewController: TabContentViewController {
    private let details: FileDetails
    private let file: DescriptorFile
    private let isAudio: Bool
    private var nowPlaying: AudioNowPlayingSession?
    private var videoPlaybackObservation: NSKeyValueObservation?
    private var startsAudioOnAppearance = false
    private var pendingStart: UUID?
    // Retained for the player's lifetime so the duplicated descriptor stays open.
    private var media: DescriptorAsset?
    private var player: AVPlayerViewController?

    private var fileName: String { URL(fileURLWithPath: details.path).lastPathComponent }

    init(details: FileDetails, file: DescriptorFile, isAudio: Bool) {
        self.isAudio = isAudio
        self.details = details
        self.file = file
        super.init(nibName: nil, bundle: nil)
        title = fileName
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        do {
            let asset = try DescriptorAsset(descriptor: file.duplicate(), name: fileName)
            media = asset
            play(asset)
        } catch {
            let status = StatusView(content: .message(
                symbol: "exclamationmark.triangle",
                title: String(localized: "Unable to Play This File"),
                detail: FailureMessage.text(for: error),
            ))
            view.addSubview(status)
            status.snp.makeConstraints { $0.edges.equalToSuperview() }
            return
        }
        viewerContainer?.confirmReplacement = { [weak self] _, perform in
            self?.pendingStart = nil
            self?.nowPlaying?.stop()
            self?.player?.player?.pause()
            perform()
        }
        viewerContainer?.refreshBarItems()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard startsAudioOnAppearance else { return }
        startsAudioOnAppearance = false
        startPlayback()
    }

    private func startPlayback() {
        let token = UUID()
        pendingStart = token
        AudioSessionActivation.activate { [weak self] in
            guard let self, pendingStart == token else { return }
            pendingStart = nil
            player?.player?.play()
        }
    }

    private func play(_ media: DescriptorAsset) {
        let controller = AVPlayerViewController()
        let playback = AVPlayer(playerItem: AVPlayerItem(asset: media.asset))
        controller.player = playback
        if isAudio {
            controller.updatesNowPlayingInfoCenter = false
            nowPlaying = AudioNowPlayingSession(player: playback, asset: media.asset, fileName: fileName)
            startsAudioOnAppearance = true
        } else {
            AudioNowPlayingSession.videoBeganPlayback(controller)
            videoPlaybackObservation = playback.observe(\.rate, options: [.new]) { [weak controller] _, _ in
                Task { @MainActor [weak controller] in
                    guard let controller, let playback = controller.player, playback.rate > 0 else { return }
                    AudioNowPlayingSession.videoBeganPlayback(controller)
                }
            }
        }
        controller.view.clipsToBounds = true
        embedViewerChild(controller, safeArea: true)
        player = controller
        if !isAudio { startPlayback() }
    }
}
