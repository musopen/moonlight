// LastFMScrobbleCoordinator.swift
//
// Watches playback and decides when a song counts as listened to under Last.fm's rules (more than
// 30 seconds long and played for half its length or four minutes). It tells Last.fm what is
// playing now and keeps a saved queue of listens, retrying later if the network or Last.fm is
// unavailable.

import Foundation
import GRDB

struct LastFMPlaybackAccumulator: Equatable {
    let duration: TimeInterval
    private(set) var listened: TimeInterval = 0
    private(set) var isPlaying = true
    private var lastPosition: TimeInterval
    private var lastUptime: TimeInterval

    init(duration: TimeInterval, position: TimeInterval, uptime: TimeInterval) {
        self.duration = duration
        self.lastPosition = position
        self.lastUptime = uptime
    }

    var requiredListeningTime: TimeInterval {
        min(duration / 2, 240)
    }

    var isEligible: Bool {
        duration > 30 && listened >= requiredListeningTime
    }

    mutating func tick(position: TimeInterval, uptime: TimeInterval) {
        defer {
            lastPosition = position
            lastUptime = uptime
        }
        guard isPlaying else { return }
        let positionDelta = position - lastPosition
        let wallDelta = max(0, uptime - lastUptime)
        guard positionDelta >= 0 else { return }
        listened += min(positionDelta, wallDelta + 0.5)
    }

    mutating func pause(position: TimeInterval, uptime: TimeInterval) {
        tick(position: position, uptime: uptime)
        isPlaying = false
    }

    mutating func resume(position: TimeInterval, uptime: TimeInterval) {
        isPlaying = true
        lastPosition = position
        lastUptime = uptime
    }

    mutating func seek(to position: TimeInterval, uptime: TimeInterval) {
        lastPosition = position
        lastUptime = uptime
    }
}

@MainActor
final class LastFMScrobbleCoordinator {
    var onSessionInvalidated: (() -> Void)?

    private struct CurrentPlay {
        let scrobble: LastFMScrobble
        var accumulator: LastFMPlaybackAccumulator
        var hasEnteredOutbox = false
    }

    private let db: DatabaseManager
    private let apiClient: LastFMAPIProviding
    private var session: LastFMSession?
    private var nowPlayingTask: Task<Void, Never>?
    private let dateProvider: () -> Date
    private let uptimeProvider: () -> TimeInterval
    private var currentPlay: CurrentPlay?
    // Keep only local IDs outside SQLite so a locked database cannot prevent recovery.
    private var receiptURL: URL? {
        let path = db.dbQueue.path
        guard !path.isEmpty, path != ":memory:" else { return nil }
        return URL(fileURLWithPath: path).appendingPathExtension("lastfm-receipt")
    }
    private var pendingDeletion: [String] = []
    private var drainTask: Task<Void, Never>?
    private var scheduledRetryTask: Task<Void, Never>?

    init(
        db: DatabaseManager,
        apiClient: LastFMAPIProviding,
        session: LastFMSession? = nil,
        dateProvider: @escaping () -> Date = Date.init,
        uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.db = db
        self.apiClient = apiClient
        self.session = session
        self.dateProvider = dateProvider
        self.uptimeProvider = uptimeProvider
    }

    func trackDidStart(_ track: Track, position: TimeInterval) {
        currentPlay = nil
        guard let session,
              let metadata = LastFMTrackMetadata(track: track)
        else { return }

        let now = dateProvider()
        sendNowPlaying(metadata, sessionKey: session.key)

        guard let duration = track.duration, duration.isFinite, duration > 30 else { return }
        let scrobble = LastFMScrobble(
            metadata: metadata,
            startedAt: Int(now.timeIntervalSince1970)
        )
        currentPlay = CurrentPlay(
            scrobble: scrobble,
            accumulator: LastFMPlaybackAccumulator(
                duration: duration,
                position: position,
                uptime: uptimeProvider()
            )
        )
    }

    func playbackPositionDidChange(_ position: TimeInterval) {
        guard var currentPlay else { return }
        currentPlay.accumulator.tick(position: position, uptime: uptimeProvider())
        self.currentPlay = currentPlay
        enqueueCurrentPlayIfEligible()
    }

    func playbackDidPause(position: TimeInterval) {
        guard var currentPlay else { return }
        currentPlay.accumulator.pause(position: position, uptime: uptimeProvider())
        self.currentPlay = currentPlay
        enqueueCurrentPlayIfEligible()
    }

    func playbackDidResume(position: TimeInterval) {
        guard var currentPlay else { return }
        currentPlay.accumulator.resume(position: position, uptime: uptimeProvider())
        self.currentPlay = currentPlay
    }

    func playbackDidSeek(to position: TimeInterval) {
        guard var currentPlay else { return }
        currentPlay.accumulator.seek(to: position, uptime: uptimeProvider())
        self.currentPlay = currentPlay
    }

    func playbackDidStop() {
        currentPlay = nil
    }

    func sessionDidBecomeAvailable(_ session: LastFMSession) {
        sessionDidBecomeInvalid()
        self.session = session
        drainOutbox()
    }

    func sessionDidBecomeInvalid() {
        session = nil
        nowPlayingTask?.cancel()
        nowPlayingTask = nil
        currentPlay = nil
        // A request already in flight may still return a successful response.
        // Let it record the result before a reconnected session reads the queue.
        drainTask?.cancel()
        scheduledRetryTask?.cancel()
        scheduledRetryTask = nil
    }

    func disconnectAndClear() throws {
        sessionDidBecomeInvalid()
        try db.write { db in
            try db.execute(sql: "DELETE FROM lastfm_scrobble_outbox")
        }
        pendingDeletion.removeAll()
        try removeReceipt()
    }

    private func removeReceipt() throws {
        guard let receiptURL else { return }
        do {
            try FileManager.default.removeItem(at: receiptURL)
        } catch CocoaError.fileNoSuchFile {
            // A prior cleanup may already have removed it.
        }
    }

    private func finishPendingDeletion() throws {
        if pendingDeletion.isEmpty {
            guard let receiptURL else { return }
            do {
                let data = try Data(contentsOf: receiptURL)
                pendingDeletion = try JSONDecoder().decode([String].self, from: data)
            } catch CocoaError.fileReadNoSuchFile {
                return
            }
        } else if let receiptURL {
            do {
                try JSONEncoder().encode(pendingDeletion).write(to: receiptURL, options: .atomic)
            } catch {
                // Still try the database. Retain the IDs in memory if both writes fail.
                NSLog("Moonlight: unable to save the Last.fm delivery receipt.")
            }
        }

        // Repeating this deletion after a crash is safe, including after SQLite committed.
        _ = try db.write { try LastFMOutboxEntry.deleteAll($0, keys: pendingDeletion) }
        pendingDeletion.removeAll()
        try removeReceipt()
    }

    private func enqueueCurrentPlayIfEligible() {
        guard let session, var currentPlay,
              currentPlay.accumulator.isEligible,
              !currentPlay.hasEnteredOutbox
        else { return }

        let entry = LastFMOutboxEntry(scrobble: currentPlay.scrobble, username: session.username, now: dateProvider())
        do {
            try db.write { db in try entry.insert(db) }
            currentPlay.hasEnteredOutbox = true
            self.currentPlay = currentPlay
            drainOutbox()
        } catch {
            NSLog("Moonlight: unable to queue a Last.fm scrobble: \(error.localizedDescription)")
        }
    }

    private func sendNowPlaying(_ metadata: LastFMTrackMetadata, sessionKey: String) {
        nowPlayingTask?.cancel()
        nowPlayingTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await apiClient.updateNowPlaying(sessionKey: sessionKey, track: metadata)
            } catch let error as LastFMAPIError where error.requiresReauthentication {
                guard !Task.isCancelled else { return }
                onSessionInvalidated?()
            } catch {
                // Last.fm explicitly says failed Now Playing requests must not be retried.
            }
        }
    }

    private func drainOutbox() {
        guard session != nil, drainTask == nil else { return }
        scheduledRetryTask?.cancel()
        scheduledRetryTask = nil
        drainTask = Task { [weak self] in
            guard let self else { return }
            await drainOutboxLoop()
            drainTask = nil
            if Task.isCancelled { drainOutbox() }
        }
    }

    private func drainOutboxLoop() async {
        guard !Task.isCancelled else { return }
        do {
            try finishPendingDeletion()
        } catch {
            scheduleRetry(after: 30)
            return
        }
        while !Task.isCancelled {
            guard let session else { return }
            let now = dateProvider()
            let entries = (try? db.read { db in
                try LastFMOutboxEntry
                    .filter(Column("username") == session.username)
                    .filter(Column("next_attempt_at") <= now)
                    .order(Column("created_at"), Column("id"))
                    .limit(50)
                    .fetchAll(db)
            }) ?? []

            guard !entries.isEmpty else {
                scheduleNextRetryIfNeeded()
                return
            }

            do {
                _ = try await apiClient.submitScrobbles(
                    sessionKey: session.key,
                    scrobbles: entries.map(\.scrobble)
                )
            } catch let error as LastFMAPIError {
                guard !Task.isCancelled else { return }
                if error.requiresReauthentication {
                    onSessionInvalidated?()
                    return
                }
                if error.isRetryableScrobbleFailure {
                    reschedule(entries)
                    scheduleNextRetryIfNeeded()
                    return
                }
            } catch {
                guard !Task.isCancelled else { return }
                reschedule(entries)
                scheduleNextRetryIfNeeded()
                return
            }

            pendingDeletion = entries.map(\.id)
            do {
                try finishPendingDeletion()
            } catch {
                if !Task.isCancelled { scheduleRetry(after: 30) }
                return
            }
        }
    }

    private func reschedule(_ entries: [LastFMOutboxEntry]) {
        let now = dateProvider()
        try? db.write { db in
            for var entry in entries {
                entry.attemptCount += 1
                let exponent = min(entry.attemptCount - 1, 7)
                let delay = min(3_600.0, 30.0 * pow(2.0, Double(exponent)))
                entry.nextAttemptAt = now.addingTimeInterval(delay)
                try entry.update(db)
            }
        }
    }

    private func scheduleNextRetryIfNeeded() {
        guard let session, scheduledRetryTask == nil else { return }
        let nextAttempt = try? db.read { db in
            try Date.fetchOne(
                db,
                sql: "SELECT MIN(next_attempt_at) FROM lastfm_scrobble_outbox WHERE username = ?",
                arguments: [session.username]
            )
        }
        guard let nextAttempt else { return }
        scheduleRetry(after: max(1, nextAttempt.timeIntervalSince(dateProvider())))
    }

    private func scheduleRetry(after delay: TimeInterval) {
        scheduledRetryTask?.cancel()
        scheduledRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            scheduledRetryTask = nil
            drainOutbox()
        }
    }
}
