import AVFoundation
import AVKit
import FilaMedia
import ImageIO
import MediaPlayer
import UIKit

@MainActor
final class AudioNowPlayingSession {
    private weak static var owner: AudioNowPlayingSession?
    private static var ownerID: UUID?
    private weak static var videoController: AVPlayerViewController?
    private static var commands: [(MPRemoteCommand, Any, Bool)] = []
    private static var skipIntervals: ([NSNumber], [NSNumber])?

    private let id = UUID()
    private let player: AVPlayer
    private var info: [String: Any]
    private var observations: [NSKeyValueObservation] = []
    private var notifications: [NSObjectProtocol] = []
    private var metadataTask: Task<Void, Never>?
    private var pendingResume: UUID?

    init(player: AVPlayer, asset: AVAsset, fileName: String) {
        self.player = player
        info = [
            MPMediaItemPropertyTitle: fileName,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        observations = [
            player.observe(\.rate, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.playbackChanged() }
            },
            player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.playbackChanged() }
            },
        ]
        if let item = player.currentItem {
            observations.append(item.observe(\.duration, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.publish() }
            })
            for name in [AVPlayerItem.timeJumpedNotification, AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification] {
                notifications.append(NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.publish() }
                })
            }
        }
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification] {
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] notification in
                Task { @MainActor [weak self] in self?.audioSessionChanged(notification) }
            })
        }
        metadataTask = Task { [weak self] in
            let metadata = await AudioMetadata.load(from: asset)
            guard !Task.isCancelled, let self else { return }
            apply(metadata)
            publish()
        }
    }

    deinit {
        metadataTask?.cancel()
        observations.forEach { $0.invalidate() }
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        player.pause()
        let token = id
        Task { @MainActor in Self.release(token, deactivateAudio: true) }
    }

    func stop() {
        pause()
        Self.release(id, deactivateAudio: true)
    }

    private func pause() {
        pendingResume = nil
        player.pause()
    }

    static func videoBeganPlayback(_ controller: AVPlayerViewController) {
        owner?.pause()
        if let ownerID { release(ownerID) }
        if videoController !== controller {
            videoController?.updatesNowPlayingInfoCenter = false
            videoController?.player?.pause()
        }
        videoController = controller
        controller.updatesNowPlayingInfoCenter = true
    }

    private func playbackChanged() {
        if player.rate > 0 { claim() }
        publish()
    }

    private func claim() {
        guard Self.ownerID != id else { return }
        Self.owner?.pause()
        Self.videoController?.updatesNowPlayingInfoCenter = false
        Self.videoController?.player?.pause()
        Self.videoController = nil
        if let previous = Self.ownerID { Self.release(previous) }
        Self.owner = self
        Self.ownerID = id
        AudioSessionActivation.activate()
        installCommands()
    }

    private static func release(_ token: UUID, deactivateAudio: Bool = false) {
        guard ownerID == token else { return }
        owner = nil
        ownerID = nil
        for (command, target, wasEnabled) in commands {
            command.removeTarget(target)
            command.isEnabled = wasEnabled
        }
        commands.removeAll()
        if let skipIntervals {
            let center = MPRemoteCommandCenter.shared()
            center.skipForwardCommand.preferredIntervals = skipIntervals.0
            center.skipBackwardCommand.preferredIntervals = skipIntervals.1
            Self.skipIntervals = nil
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        if deactivateAudio { AudioSessionActivation.deactivate() }
    }

    private func audioSessionChanged(_ notification: Notification) {
        guard Self.ownerID == id else { return }
        let interruption = notification.name == AVAudioSession.interruptionNotification
            && (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began
        let routeRemoved = notification.name == AVAudioSession.routeChangeNotification
            && (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) == .oldDeviceUnavailable
        if interruption || routeRemoved { pause() }
        publish()
    }

    private func apply(_ metadata: AudioMetadata) {
        let fields: [(String, Any?)] = [
            (MPMediaItemPropertyTitle, metadata.title), (MPMediaItemPropertyArtist, metadata.artist),
            (MPMediaItemPropertyAlbumTitle, metadata.album), (MPMediaItemPropertyAlbumArtist, metadata.albumArtist),
            (MPMediaItemPropertyComposer, metadata.composer), (MPMediaItemPropertyGenre, metadata.genre),
            (MPMediaItemPropertyAlbumTrackNumber, metadata.trackNumber), (MPMediaItemPropertyAlbumTrackCount, metadata.trackCount),
            (MPMediaItemPropertyDiscNumber, metadata.discNumber), (MPMediaItemPropertyDiscCount, metadata.discCount),
        ]
        for (key, value) in fields {
            if let value { info[key] = value }
        }
        if let data = metadata.artwork,
           let source = CGImageSourceCreateWithData(data as CFData, nil),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceThumbnailMaxPixelSize: 1024,
               kCGImageSourceCreateThumbnailWithTransform: true,
           ] as CFDictionary)
        {
            let artwork = UIImage(cgImage: image)
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
    }

    private var duration: Double? {
        guard let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    private func publish() {
        guard Self.ownerID == id else { return }
        let elapsed = player.currentTime().seconds
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed.isFinite ? max(0, elapsed) : 0
        info[MPNowPlayingInfoPropertyPlaybackRate] = player.timeControlStatus == .playing ? player.rate : 0
        info[MPMediaItemPropertyPlaybackDuration] = duration
        let center = MPRemoteCommandCenter.shared()
        let seekable = duration != nil
        center.changePlaybackPositionCommand.isEnabled = seekable
        center.skipForwardCommand.isEnabled = seekable
        center.skipBackwardCommand.isEnabled = seekable
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private enum Action { case play, pause, toggle, stop, seek(Double), skip(Double) }

    private func installCommands() {
        let center = MPRemoteCommandCenter.shared()
        add(center.playCommand) { _ in .play }
        add(center.pauseCommand) { _ in .pause }
        add(center.togglePlayPauseCommand) { _ in .toggle }
        add(center.stopCommand) { _ in .stop }
        add(center.changePlaybackPositionCommand) {
            ($0 as? MPChangePlaybackPositionCommandEvent).flatMap { $0.positionTime.isFinite ? .seek($0.positionTime) : nil }
        }
        Self.skipIntervals = (center.skipForwardCommand.preferredIntervals, center.skipBackwardCommand.preferredIntervals)
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
        add(center.skipForwardCommand) {
            ($0 as? MPSkipIntervalCommandEvent).flatMap { $0.interval.isFinite ? .skip($0.interval) : nil }
        }
        add(center.skipBackwardCommand) {
            ($0 as? MPSkipIntervalCommandEvent).flatMap { $0.interval.isFinite ? .skip(-$0.interval) : nil }
        }
    }

    private func add(_ command: MPRemoteCommand, action: @escaping (MPRemoteCommandEvent) -> Action?) {
        let wasEnabled = command.isEnabled
        let target = command.addTarget { [weak self] event in
            guard let self else { return .noSuchContent }
            guard let action = action(event) else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self, Self.ownerID == self.id else { return }
                perform(action)
            }
            return .success
        }
        command.isEnabled = true
        Self.commands.append((command, target, wasEnabled))
    }

    private func perform(_ action: Action) {
        switch action {
        case .play: resume()
        case .pause: pause()
        case .toggle: if player.rate == 0, pendingResume == nil { resume() } else { pause() }
        case .stop: stop()
        case let .seek(seconds): seek(to: seconds)
        case let .skip(seconds): seek(to: player.currentTime().seconds + seconds)
        }
        publish()
    }

    private func resume() {
        guard pendingResume == nil else { return }
        if let duration, player.currentTime().seconds >= duration { seek(to: 0) }
        let token = UUID()
        pendingResume = token
        AudioSessionActivation.activate { [weak self] in
            guard let self, pendingResume == token else { return }
            pendingResume = nil
            guard Self.ownerID == id else { return }
            player.play()
        }
    }

    private func seek(to seconds: Double) {
        guard seconds.isFinite, let duration else { return }
        player.seek(to: CMTime(seconds: min(max(seconds, 0), duration), preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor [weak self] in self?.publish() }
        }
    }
}

// Serialized off the main thread to avoid media-server hangs and preserve activate/deactivate ordering.
enum AudioSessionActivation {
    private static let queue = DispatchQueue(label: "wiki.qaq.fila.audio-session", qos: .userInitiated)

    static func activate(then ready: @escaping @MainActor () -> Void = {}) {
        queue.async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback)
            try? session.setActive(true)
            Task { @MainActor in ready() }
        }
    }

    static func deactivate() {
        queue.async { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
}
