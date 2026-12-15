// AVFoundationPlayer.swift
//
// The Mac's audio player: it actually plays track files using Apple's built-in media framework. It
// reports play/pause state and playback position, lines up the next song in advance for gapless
// playback, and reports errors for files that cannot play. It exposes the current audio output for AirPlay.

import AVFoundation
import Combine
import Foundation
import OSLog

@MainActor
final class AVFoundationPlayer: NSObject, PlaybackEngine, AirPlayRouteProviding {
    private let player = AVQueuePlayer()
    private var timeObserver: Any?
    private var currentItem: AVPlayerItem?
    private var queuedNextItem: AVPlayerItem?
    private var deferredNextURL: URL?
    private var currentURL: URL?
    private var startupObserver: AnyCancellable?
    private var startupTime: TimeInterval?
    private let startupLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Moonlight", category: "PlaybackStartup")

    private let stateSubject = CurrentValueSubject<PlaybackState, Never>(.stopped)
    private let timeSubject = CurrentValueSubject<TimeInterval, Never>(0)
    private let itemTransitionSubject = PassthroughSubject<Void, Never>()
    private let externalPlaybackActiveSubject = CurrentValueSubject<Bool, Never>(false)
    private let audioOutputDeviceUniqueIDSubject = CurrentValueSubject<String?, Never>(nil)
    private var cancellables = Set<AnyCancellable>()
    private var itemStatusCancellables: [ObjectIdentifier: AnyCancellable] = [:]
    private var queuedNextFailure: String?

    var state: PlaybackState { stateSubject.value }
    var currentTime: TimeInterval {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : 0
    }
    var duration: TimeInterval {
        let seconds = player.currentItem?.duration.seconds ?? 0
        return seconds.isFinite ? seconds : 0
    }
    var statePublisher: AnyPublisher<PlaybackState, Never> { stateSubject.eraseToAnyPublisher() }
    var timePublisher: AnyPublisher<TimeInterval, Never> { timeSubject.eraseToAnyPublisher() }
    var itemTransitionPublisher: AnyPublisher<Void, Never> { itemTransitionSubject.eraseToAnyPublisher() }
    var airPlayRoutePickerPlayer: AVPlayer { player }
    var externalPlaybackActive: Bool { player.isExternalPlaybackActive }
    var audioOutputDeviceUniqueID: String? { player.audioOutputDeviceUniqueID }
    var externalPlaybackActivePublisher: AnyPublisher<Bool, Never> {
        externalPlaybackActiveSubject.eraseToAnyPublisher()
    }
    var audioOutputDeviceUniqueIDPublisher: AnyPublisher<String?, Never> {
        audioOutputDeviceUniqueIDSubject.eraseToAnyPublisher()
    }

    override init() {
        super.init()
        player.actionAtItemEnd = .advance
        player.automaticallyWaitsToMinimizeStalling = true
        player.allowsExternalPlayback = false
        AVOutputContextSPI.attach(AVOutputContextSPI.sharedAudioContext, to: player)
        RouteVolumeDiagnostics.reset()
        RouteVolumeDiagnostics.log("AVFoundationPlayer init allowsExternalPlayback=\(player.allowsExternalPlayback) externalPlaybackActive=\(player.isExternalPlaybackActive) audioOutputDeviceUniqueID=\(player.audioOutputDeviceUniqueID ?? "nil")")
        externalPlaybackActiveSubject.send(player.isExternalPlaybackActive)
        audioOutputDeviceUniqueIDSubject.send(player.audioOutputDeviceUniqueID)

        player.publisher(for: \.isExternalPlaybackActive, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isActive in
                RouteVolumeDiagnostics.log("AVPlayer externalPlaybackActive changed: \(isActive)")
                self?.externalPlaybackActiveSubject.send(isActive)
            }
            .store(in: &cancellables)

        player.publisher(for: \.audioOutputDeviceUniqueID, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] deviceUID in
                RouteVolumeDiagnostics.log("AVPlayer audioOutputDeviceUniqueID changed: \(deviceUID ?? "nil")")
                self?.audioOutputDeviceUniqueIDSubject.send(deviceUID)
            }
            .store(in: &cancellables)

        player.publisher(for: \.timeControlStatus, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, self.currentItem != nil,
                      status == self.player.timeControlStatus else { return }
                switch status {
                case .playing:
                    guard self.state == .loading || self.state == .playing else { return }
                    self.logStartup("playing")
                    self.startupTime = nil
                    self.startupObserver = nil
                    if self.state != .playing { self.stateSubject.send(.playing) }
                    if let url = self.deferredNextURL {
                        self.prepareNext(url: url)
                    }
                case .waitingToPlayAtSpecifiedRate:
                    if self.state == .playing { self.stateSubject.send(.loading) }
                default:
                    break
                }
            }
            .store(in: &cancellables)

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.12, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self, time.seconds.isFinite else { return }
                self.timeSubject.send(time.seconds)
            }
        }

        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .compactMap { @Sendable in $0.object as? AVPlayerItem }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item in self?.itemDidFinish(item) }
            .store(in: &cancellables)
    }

    func play(url: URL, nextURL: URL? = nil) throws {
        startupTime = ProcessInfo.processInfo.systemUptime
        let item = makeItem(url: url)
        player.removeAllItems()
        clearItemStatusObservers()
        currentItem = item
        queuedNextItem = nil
        queuedNextFailure = nil
        currentURL = url
        player.insert(item, after: nil)
        observeStatus(of: item)
        deferredNextURL = nextURL
        startPlayback(of: item)
    }

    private func startPlayback(of item: AVPlayerItem) {
        stateSubject.send(.loading)
        // Bypass the initial stall prediction once audio is available. Keep
        // automatic buffering for any later interruptions to the stream.
        startupObserver = item.publisher(for: \.status)
            .combineLatest(item.publisher(for: \.isPlaybackBufferEmpty))
            .first { status, empty in status == .readyToPlay && !empty }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                guard let self, let item, self.player.currentItem === item,
                      self.state == .loading, !item.isPlaybackBufferEmpty,
                      self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
                self.player.playImmediately(atRate: 1)
            }
        PlaybackTrace.mark("AVPlayer.play")
        player.play()
    }

    func prepareNext(url: URL?) {
        deferredNextURL = nil
        if let queuedNextItem {
            player.remove(queuedNextItem)
            removeStatusObserver(for: queuedNextItem)
            self.queuedNextItem = nil
        }
        queuedNextFailure = nil

        guard let currentItem, let url else { return }
        if state == .loading {
            deferredNextURL = url
            return
        }
        PlaybackTrace.mark("preparing next")
        let item = makeItem(url: url)
        guard player.canInsert(item, after: currentItem) else { return }
        player.insert(item, after: currentItem)
        queuedNextItem = item
        observeStatus(of: item)
    }

    func pause() {
        startupObserver = nil
        startupTime = nil
        player.pause()
        stateSubject.send(.paused)
    }

    func resume() {
        guard let currentItem else { return }
        startupTime = ProcessInfo.processInfo.systemUptime
        startPlayback(of: currentItem)
    }

    func stop() {
        clearPlaybackItems()
        stateSubject.send(.stopped)
    }

    private func clearPlaybackItems() {
        player.pause()
        player.removeAllItems()
        clearItemStatusObservers()
        currentItem = nil
        queuedNextItem = nil
        queuedNextFailure = nil
        deferredNextURL = nil
        currentURL = nil
        startupObserver = nil
        startupTime = nil
        timeSubject.send(0)
    }

    func seek(to time: TimeInterval) {
        let cmTime = CMTime(seconds: time, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setVolume(_ volume: Float) {
        player.volume = max(0, min(1, volume))
    }

    private func observeStatus(of item: AVPlayerItem) {
        let identifier = ObjectIdentifier(item)
        itemStatusCancellables[identifier] = item.publisher(for: \.status, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                guard let self, let item else { return }
                if status == .readyToPlay, item === self.currentItem {
                    self.logStartup("ready")
                }
                guard status == .failed else { return }
                let message = item.error?.localizedDescription ?? "This track could not be played."
                if item === self.currentItem {
                    self.failPlayback(message)
                } else if item === self.queuedNextItem {
                    // The current item is still playing. Surface this failure at the
                    // transition rather than reporting a global playback error early.
                    self.queuedNextFailure = message
                }
            }
    }

    private func logStartup(_ stage: String) {
        PlaybackTrace.mark(stage)
        guard let startupTime else { return }
        let source = currentURL?.isFileURL == true ? "File" : "Stream"
        let elapsed = ProcessInfo.processInfo.systemUptime - startupTime
        startupLogger.info("\(source, privacy: .public) \(stage, privacy: .public) after \(elapsed, format: .fixed(precision: 3)) seconds")
    }

    private func removeStatusObserver(for item: AVPlayerItem) {
        itemStatusCancellables.removeValue(forKey: ObjectIdentifier(item))
    }

    private func clearItemStatusObservers() {
        itemStatusCancellables.removeAll()
    }

    private func failPlayback(_ message: String) {
        clearPlaybackItems()
        stateSubject.send(.error(message))
    }

    /// Options applied to every playback asset.
    ///
    /// Deliberately empty. Requesting precise duration and timing can require
    /// substantial advance parsing for formats without enough timing summary data.
    /// It delayed a 305 MB FLAC by about 60 seconds on a slow external volume. Track
    /// duration comes from the library scan, and playback does not require it.
    static let assetOptions: [String: Any] = [:]

    private func makeItem(url: URL) -> AVPlayerItem {
        let asset = AVURLAsset(url: url, options: Self.assetOptions)
        let item = AVPlayerItem(asset: asset)
        if !url.isFileURL { item.preferredForwardBufferDuration = 1 }
        return item
    }

    private func itemDidFinish(_ finishedItem: AVPlayerItem) {
        guard finishedItem === currentItem else { return }

        if let nextItem = queuedNextItem {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.currentItem === finishedItem, self.queuedNextItem === nextItem else { return }
                let nextFailure = self.queuedNextFailure
                    ?? (nextItem.status == .failed
                        ? nextItem.error?.localizedDescription ?? "This track could not be played."
                        : nil)
                self.removeStatusObserver(for: finishedItem)

                if let nextFailure {
                    self.failPlayback(nextFailure)
                    return
                }

                self.currentItem = nextItem
                self.currentURL = (nextItem.asset as? AVURLAsset)?.url
                self.queuedNextItem = nil
                self.queuedNextFailure = nil
                self.stateSubject.send(self.player.timeControlStatus == .playing ? .playing : .loading)
                self.itemTransitionSubject.send()
            }
        } else {
            stateSubject.send(.stopped)
        }
    }

    isolated deinit {
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
        }
    }
}
