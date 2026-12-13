// LastFMIntegration.swift
//
// Manages the user's connection to Last.fm, a service that keeps a history of the music you listen
// to. It walks the user through signing in via the Last.fm website, remembers the connection,
// reports its status to Settings, and handles disconnecting or an expired sign-in.

import AppKit
import Foundation
import GRDB

enum LastFMConnectionStatus: Equatable {
    case unavailable
    case disconnected
    case requestingAuthorization
    case awaitingAuthorization
    case connecting
    case connected(username: String)
    case needsReconnection
    case error(String)
}

@MainActor
final class LastFMIntegration: ObservableObject {
    @Published private(set) var status: LastFMConnectionStatus

    let coordinator: LastFMScrobbleCoordinator

    private let db: DatabaseManager
    private var authorizationTask: Task<Void, Never>?
    private let configuration: LastFMConfiguration
    private let apiClient: LastFMAPIProviding
    private let sessionStore: LastFMSessionStoring
    private let openURL: (URL) -> Void
    private var pendingToken: String?

    init(
        db: DatabaseManager,
        configuration: LastFMConfiguration = .bundled(),
        apiClient: LastFMAPIProviding? = nil,
        sessionStore: LastFMSessionStoring = LastFMKeychainStore(),
        openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.db = db
        self.configuration = configuration
        let resolvedClient = apiClient ?? LastFMAPIClient(configuration: configuration)
        self.apiClient = resolvedClient
        self.sessionStore = sessionStore
        self.openURL = openURL
        self.coordinator = LastFMScrobbleCoordinator(
            db: db,
            apiClient: resolvedClient
        )

        status = configuration.isConfigured ? .disconnected : .unavailable

        coordinator.onSessionInvalidated = { [weak self] in
            self?.invalidateSession()
        }
        guard configuration.isConfigured else { return }
        do {
            let blocked = try db.read {
                try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key = 'lastfm_blocked'")
            }
            if blocked == "disconnect" {
                disconnect()
            } else if blocked != nil {
                status = .needsReconnection
            } else if let session = try sessionStore.loadSession() {
                status = .connected(username: session.username)
                coordinator.sessionDidBecomeAvailable(session)
            }
        } catch {
            status = .error(error.localizedDescription)
        }
    }

    func beginAuthorization() {
        guard configuration.isConfigured else {
            status = .unavailable
            return
        }
        status = .requestingAuthorization
        pendingToken = nil

        authorizationTask?.cancel()
        authorizationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let token = try await apiClient.fetchRequestToken()
                guard !Task.isCancelled else { return }
                guard let url = authorizationURL(token: token) else {
                    throw LastFMAPIError.invalidResponse
                }
                pendingToken = token
                status = .awaitingAuthorization
                openURL(url)
            } catch {
                guard !Task.isCancelled else { return }
                status = .error(error.localizedDescription)
            }
        }
    }

    func completeAuthorization() {
        guard let pendingToken else {
            status = .error("Start Last.fm authorization first.")
            return
        }
        status = .connecting

        authorizationTask?.cancel()
        authorizationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let session = try await apiClient.fetchSession(token: pendingToken)
                guard !Task.isCancelled else { return }
                try sessionStore.saveSession(session)
                try db.write { try $0.execute(sql: "DELETE FROM settings WHERE key = 'lastfm_blocked'") }
                self.pendingToken = nil
                status = .connected(username: session.username)
                coordinator.sessionDidBecomeAvailable(session)
            } catch let error as LastFMAPIError {
                guard !Task.isCancelled else { return }
                if case .api(code: 14, message: _) = error {
                    status = .awaitingAuthorization
                } else if case .api(code: 15, message: _) = error {
                    self.pendingToken = nil
                    status = .error("The Last.fm authorization expired. Please connect again.")
                } else {
                    status = .error(error.localizedDescription)
                }
            } catch {
                guard !Task.isCancelled else { return }
                status = .error(error.localizedDescription)
            }
        }
    }

    func disconnect() {
        blockSession(disconnecting: true)
    }

    private func invalidateSession() {
        blockSession(disconnecting: false)
    }

    private func blockSession(disconnecting: Bool) {
        authorizationTask?.cancel()
        pendingToken = nil
        coordinator.sessionDidBecomeInvalid()
        var cleanupFailed = false
        do {
            try db.write {
                try $0.execute(sql: "INSERT OR REPLACE INTO settings (key, value) VALUES ('lastfm_blocked', ?)",
                               arguments: [disconnecting ? "disconnect" : "invalid"])
            }
        } catch { cleanupFailed = true }
        do { try sessionStore.deleteSession() } catch { cleanupFailed = true }
        if disconnecting {
            do { try coordinator.disconnectAndClear() } catch { cleanupFailed = true }
        }
        if cleanupFailed {
            status = .error("Scrobbling stopped. Moonlight could not finish clearing Last.fm data. Restart to retry or reconnect.")
        } else {
            status = disconnecting ? .disconnected : .needsReconnection
        }
    }

    private func authorizationURL(token: String) -> URL? {
        var components = URLComponents(string: "https://www.last.fm/api/auth/")
        components?.queryItems = [
            URLQueryItem(name: "api_key", value: configuration.apiKey),
            URLQueryItem(name: "token", value: token)
        ]
        return components?.url
    }
}
