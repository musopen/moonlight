// MobilePlaybackController.swift
//
// Plays music on iPhone and iPad. It keeps the play queue, handles play, pause, skip and seeking,
// and responds to headphone, lock screen and Control Center buttons. It also shows the current
// song on the lock screen, and reports back when a file turns out to be missing so the library can
// mark it unavailable.

import AVFoundation
import MediaPlayer
import UIKit

// Route negotiation can block. Keep it off the UI thread and serialize activations.
private actor PlaybackSession {
    static let shared = PlaybackSession()

    private var configured = false

    func activate() throws {
        try Task.checkCancellation()
        let session = AVAudioSession.sharedInstance()
        if !configured {
            try session.setCategory(.playback, mode: .default, options: [.allowAirPlay, .allowBluetoothA2DP])
            configured = true
        }
        try Task.checkCancellation()
        try session.setActive(true)
    }
}

@MainActor
final class MobilePlaybackController: ObservableObject {
    @Published private(set) var currentTrack: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0

    var didFailActivation: ((String) -> Void)?
    var didBeginTrack: ((Track) -> Void)?
    var artworkDataProvider: ((Track) -> Data?)?

    /// Called when a track the library advertises as playable turns out not to be.
    /// The library model uses this to correct `availability_status` and tell the
    /// user, instead of leaving the transport claiming to play silence.
    var didFailTrack: ((Track, String) -> Void)?

    private let player = AVPlayer()
    private var activationTask: Task<Void, Never>?
    private var commandTargets: [(MPRemoteCommand, Any)] = []
    private var queue: [Track] = []
    private var queueIndex = 0
    private var resumeAfterInterruption = false
    private var pendingStart = false
    private var timeObserver: Any?
    private var notificationTokens: [NSObjectProtocol] = []
    private var itemStatusObservation: NSKeyValueObservation?

    init() {
        observeAudioSession()
        configureRemoteCommands()
        observePlayer()
    }

    isolated deinit {
        activationTask?.cancel()
        for (command, target) in commandTargets { command.removeTarget(target) }
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
    }

    func play(_ track: Track, queue: [Track], startingAt index: Int? = nil) {
        let selected = index ?? queue.firstIndex { $0.hasSameIdentity(as: track) }
        guard let selected, queue.indices.contains(selected),
              queue[selected].hasSameIdentity(as: track), track.isAvailable, queue[selected].isAvailable else { return }
        let available = queue.filter(\.isAvailable)
        let position = queue.prefix(selected).filter(\.isAvailable).count
        if position == queueIndex, currentTrack?.hasSameIdentity(as: track) == true,
           player.currentItem != nil, player.currentItem?.status != .failed {
            self.queue = available
            if !isPlaying { togglePlayPause() }
            return
        }
        startItem(in: available, at: position)
    }

    private func startItem(in items: [Track], at index: Int) {
        let track = items[index]
        guard track.isAvailable else { return }

        // Resolve through the container resolver rather than trusting the stored
        // string: rows written before v14 hold an absolute path from a previous
        // install, and the user can delete files out from under us via Files.app.
        guard let url = ContainerPathResolver.existingURL(forStoredFileURL: track.fileURL) else {
            didFailTrack?(track, "\(track.displayTitle) is no longer on this device.")
            return
        }

        queue = items
        queueIndex = index
        pendingStart = true
        currentTrack = track
        currentTime = 0
        duration = track.duration ?? 0
        replaceCurrentItem(with: AVPlayerItem(url: url))
        requestPlayback(for: .playbackRequested)
        updateNowPlaying()
    }

    func togglePlayPause() {
        resumeAfterInterruption = false
        guard player.currentItem != nil else { return }
        if isPlaying {
            activationTask?.cancel()
            player.pause()
            isPlaying = false
        } else {
            requestPlayback(for: .playbackRequested)
        }
        updateNowPlayingRate()
    }

    func seek(to value: TimeInterval) {
        guard value.isFinite else { return }
        let bounded = min(max(0, value), max(duration, 0))
        player.seek(to: CMTime(seconds: bounded, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = bounded
        updateNowPlayingRate()
    }

    func next() {
        guard !queue.isEmpty else { return }
        startItem(in: queue, at: (queueIndex + 1) % queue.count)
    }

    func previous() {
        if currentTime > 3 { seek(to: 0); return }
        guard !queue.isEmpty else { return }
        startItem(in: queue, at: (queueIndex - 1 + queue.count) % queue.count)
    }

    /// Swaps in a new item and rebinds failure observation to it. `AVPlayer`
    /// reports a bad file only through the item's `status`, so an item installed
    /// without this observer fails silently and forever.
    private func replaceCurrentItem(with item: AVPlayerItem) {
        activationTask?.cancel()
        resumeAfterInterruption = false
        player.pause()
        itemStatusObservation = item.observe(\.status, options: [.new]) { @Sendable [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    let resolved = item.duration.seconds
                    if resolved.isFinite && resolved > 0 { self.duration = resolved }
                    self.updateNowPlaying()
                case .failed:
                    self.handlePlaybackFailure(item.error)
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }
        player.replaceCurrentItem(with: item)
    }

    private func handlePlaybackFailure(_ error: Error?) {
        guard let track = currentTrack else { return }
        let reason = error?.localizedDescription ?? "the file could not be opened."
        let message = "\(track.displayTitle) could not be played: \(reason)"
        guard case .stopAndPresentError(let presentedMessage) = MobilePlaybackItemPolicy.action(
            for: .failed(message)
        ) else { return }
        player.pause()
        isPlaying = false
        pendingStart = false
        itemStatusObservation = nil
        player.replaceCurrentItem(with: nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        didFailTrack?(track, presentedMessage)
    }

    private func observeAudioSession() {
        let session = AVAudioSession.sharedInstance()
        notificationTokens.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in self?.handleInterruption(raw, options: options) }
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            Task { @MainActor in self?.handleRouteLoss() }
        })
    }

    private func register(_ command: MPRemoteCommand, handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
        commandTargets.append((command, command.addTarget(handler: handler)))
    }

    private func configureRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()
        register(commands.playCommand) { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == false { self?.togglePlayPause() } }
            return .success
        }
        register(commands.pauseCommand) { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == true { self?.togglePlayPause() } }
            return .success
        }
        register(commands.togglePlayPauseCommand) { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        register(commands.nextTrackCommand) { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        register(commands.previousTrackCommand) { [weak self] _ in Task { @MainActor in self?.previous() }; return .success }
        register(commands.changePlaybackPositionCommand) { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
    }

    private func observePlayer() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, let item = self.player.currentItem else { return }
                let time = item.currentTime()
                if self.pendingStart, self.player.timeControlStatus == .playing, time.seconds > 0,
                   let track = self.currentTrack {
                    self.pendingStart = false
                    self.didBeginTrack?(track)
                }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                if let seconds = self.player.currentItem?.duration.seconds, seconds.isFinite { self.duration = seconds }
            }
        }
        notificationTokens.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            guard let item = note.object as? AVPlayerItem else { return }
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.next()
            }
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            guard let failedItem = note.object as? AVPlayerItem else { return }
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in
                guard let self, self.player.currentItem === failedItem else { return }
                self.handlePlaybackFailure(error)
            }
        })
    }

    private func handleInterruption(_ raw: UInt, options: UInt) {
        guard let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began {
            resumeAfterInterruption = isPlaying
            activationTask?.cancel()
            player.pause(); isPlaying = false; updateNowPlayingRate()
        } else if type == .ended {
            defer { resumeAfterInterruption = false }
            guard resumeAfterInterruption, player.currentItem != nil,
                  AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) else { return }
            // iOS deactivated the session on `.began`; resuming without
            // reactivating leaves the transport claiming to play, in silence.
            requestPlayback(for: .interruptionEndedShouldResume); updateNowPlayingRate()
        }
    }

    private func requestPlayback(for event: MobileAudioSessionEvent) {
        guard MobileAudioSessionPolicy.requiresActivation(for: event), let item = player.currentItem else { return }
        activationTask?.cancel()
        isPlaying = true
        activationTask = Task { [weak self, weak item] in
            do {
                try await PlaybackSession.shared.activate()
                guard let self, let item, !Task.isCancelled, self.isPlaying,
                      self.player.currentItem === item else { return }
                self.player.play()
            } catch {
                guard let self, let item, !Task.isCancelled, self.isPlaying,
                      self.player.currentItem === item else { return }
                self.isPlaying = false
                self.updateNowPlayingRate()
                self.didFailActivation?(error.localizedDescription)
            }
        }
    }

    private func handleRouteLoss() {
        resumeAfterInterruption = false
        activationTask?.cancel()
        player.pause(); isPlaying = false; updateNowPlayingRate()
    }

    private func updateNowPlaying() {
        guard let track = currentTrack else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = Self.nowPlayingInfo(
            for: track,
            duration: duration,
            currentTime: currentTime,
            isPlaying: isPlaying,
            artworkData: artworkDataProvider?(track)
        )
    }

    static func nowPlayingInfo(
        for track: Track,
        duration: TimeInterval,
        currentTime: TimeInterval,
        isPlaying: Bool,
        artworkData: Data?
    ) -> [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.displayTitle,
            MPMediaItemPropertyArtist: track.displayArtist,
            MPMediaItemPropertyAlbumTitle: track.displayAlbum,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let artworkData, let image = UIImage(data: artworkData) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
        }
        return info
    }

    private func updateNowPlayingRate() {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
