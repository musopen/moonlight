// Shares one user-selected snapshot of local music until the device disconnects.
import SwiftUI
import CryptoKit
import Network
import GRDB

struct PhoneLibrary {
    struct Choice: Identifiable {
        let id: String
        let name: String
        let tracks: Set<String>
        var playlist: ListInfo?
    }
    struct ListInfo: Codable {
        struct Member: Codable {
            var playlistEntryID: String
            var trackSyncID: String
            var orderingKey: String
        }
        var playlistID: String
        var name: String
        var entries: [Member]
    }
    struct Song: Codable {
        var trackSyncID: String
        var relativePath: String
        var byteCount: Int64
        var format: String
        var title: String?
        var artist: String?
        var album: String?
        var albumArtist: String?
        var composer: String?
        var genre: String?
        var year: Int?
        var trackNumber: Int?
        var discNumber: Int?
        var duration: Double?
        var audioHash: String?
        var originalFilename: String?
    }
    struct Snapshot: Codable {
        var protocolVersion = 1
        var generatedAt = Date()
        var libraryName = "Moonlight"
        var sourceID: String?
        var tracks: [Song]
        var playlists: [ListInfo]
    }
    var files: [String: URL] = [:]
    var songs: [String: Song] = [:]
    var groups: [String: [Choice]] = [:]

    static func read(_ manager: DatabaseManager) throws -> Self {
        let (tracks, lists) = try manager.read { db in
            let tracks = try Track.fetchAll(db, sql: "SELECT * FROM tracks WHERE availability_status='available' ORDER BY id")
            let lists = try Playlist.fetchAll(db, sql: "SELECT * FROM playlists WHERE deleted_at IS NULL AND kind='manual' ORDER BY name").map { list in
                let entries = try Row.fetchAll(db, sql: """
                    SELECT pt.playlist_entry_id, t.track_sync_id, pt.ordering_key FROM playlist_tracks pt
                    JOIN tracks t ON t.id=pt.track_id WHERE pt.playlist_id=? AND pt.deleted_at IS NULL ORDER BY pt.ordering_key
                    """, arguments: [list.id])
                return ListInfo(playlistID: list.playlistSyncId, name: list.name, entries: entries.compactMap { row in
                    guard let id: String = row["playlist_entry_id"], let key: String = row["ordering_key"] else { return nil }
                    return ListInfo.Member(playlistEntryID: id, trackSyncID: row["track_sync_id"], orderingKey: key)
                })
            }
            return (tracks, lists)
        }
        var library = Self()
        for track in tracks {
            let id = track.trackSyncId
            guard UUID(uuidString: id) != nil, library.files[id] == nil,
                  let url = URL(string: track.fileURL), url.isFileURL,
                  ["mp3","flac","m4a","ogg","opus","wav","aif","aiff","aac","alac","m4b","caf"].contains(url.pathExtension.lowercased()),
                  let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  properties.isRegularFile == true, let size = properties.fileSize, size > 0 else { continue }
            library.files[id] = url
            let ext = url.pathExtension.lowercased()
            library.songs[id] = Song(trackSyncID: id, relativePath: "\(id).\(ext)", byteCount: Int64(size),
                                     format: ext, title: track.title, artist: track.artist, album: track.album,
                                     albumArtist: track.albumArtist, composer: track.composer, genre: track.genre,
                                     year: track.year, trackNumber: track.trackNumber, discNumber: track.discNumber,
                                     duration: track.duration, originalFilename: url.lastPathComponent)
        }
        for category in ["Albums", "Artists"] {
            let groups = Dictionary(grouping: library.songs.values) { song in
                let artist = song.albumArtist ?? song.artist ?? "Unknown Artist"
                return category == "Albums" ? (song.album ?? "Unknown Album") + " · " + artist : artist
            }
            library.groups[category] = groups.map { title, songs in
                Choice(id: category + title, name: title, tracks: Set(songs.map(\.trackSyncID)))
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        library.groups["Playlists"] = lists.compactMap { list in
            var available = list
            available.entries.removeAll { library.files[$0.trackSyncID] == nil }
            guard !available.entries.isEmpty else { return nil }
            return Choice(id: "playlist-" + list.playlistID, name: list.name,
                          tracks: Set(available.entries.map(\.trackSyncID)), playlist: available)
        }
        return library
    }

    func snapshot(_ ids: Set<String>, all: Bool) -> Snapshot {
        let choices = groups.values.flatMap { $0 }.filter { all || ids.contains($0.id) }
        let selected = all ? Set(songs.keys) : choices.reduce(into: Set<String>()) { $0.formUnion($1.tracks) }
        return Snapshot(tracks: selected.sorted().compactMap { songs[$0] }, playlists: choices.compactMap(\.playlist))
    }
}

private enum PhoneMessage: Codable {
    struct Hello: Codable { let protocolVersion: Int }
    case hello(Hello)
    case manifest(PhoneLibrary.Snapshot)
    case getFile(trackSyncID: String, offset: Int64)
    case fileHeader(trackSyncID: String, byteCount: Int64)
    case failure(reason: String)
    case done
}

private struct PhoneChannel {
    let socket: NWConnection

    func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            socket.receive(minimumIncompleteLength: count, maximumLength: count) { bytes, _, _, error in
                if let bytes, bytes.count == count { continuation.resume(returning: bytes) }
                else { continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET)) }
            }
        }
    }

    func request() async throws -> PhoneMessage {
        let size = try await read(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (1...64*1024*1024).contains(size) else { throw CocoaError(.coderReadCorrupt) }
        let bytes = try await read(size)
        return try JSONDecoder().decode(PhoneMessage.self, from: bytes)
    }

    func send(_ message: PhoneMessage) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try await frame(encoder.encode(message))
    }

    func frame(_ bytes: Data) async throws {
        var length = UInt32(bytes.count).bigEndian
        var payload = withUnsafeBytes(of: &length) { Data($0) }
        payload.append(bytes)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            socket.send(content: payload, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func serve(_ selection: PhoneLibrary.Snapshot, files: [String: URL]) async throws {
        guard case .hello(let hello) = try await request(), hello.protocolVersion == 1 else {
            throw CocoaError(.coderReadCorrupt)
        }
        var manifest = selection
        let key = "MoonlightTransferSource"
        let sourceID = UserDefaults.standard.string(forKey: key) ?? UUID().uuidString
        UserDefaults.standard.set(sourceID, forKey: key)
        manifest.sourceID = sourceID
        // Read only selected local files. Verify the receiver gets the same
        // bytes even when an edit leaves file size unchanged.
        for index in manifest.tracks.indices {
            let id = manifest.tracks[index].trackSyncID
            guard let url = files[id] else { throw CocoaError(.fileNoSuchFile) }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var digest = SHA256()
            while let chunk = try file.read(upToCount: 512 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                digest.update(data: chunk)
            }
            manifest.tracks[index].audioHash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        }
        try await send(.manifest(manifest))
        let allowed = Dictionary(uniqueKeysWithValues: selection.tracks.map { ($0.trackSyncID, $0) })
        while true {
            let message = try await request()
            if case .done = message { return }
            guard case .getFile(let id, let offset) = message,
                  let song = allowed[id], let url = files[id], (0...song.byteCount).contains(offset) else {
                try await send(.failure(reason: "This file is outside the selection."))
                return
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard try file.seekToEnd() == song.byteCount else { throw CocoaError(.fileReadUnknown) }
            try file.seek(toOffset: UInt64(offset))
            var remaining = song.byteCount - offset
            try await send(.fileHeader(trackSyncID: id, byteCount: remaining))
            while remaining > 0 {
                guard let bytes = try file.read(upToCount: min(256 * 1024, Int(remaining))), !bytes.isEmpty else {
                    throw CocoaError(.fileReadUnknown)
                }
                try await frame(bytes)
                remaining -= Int64(bytes.count)
            }
        }
    }
}

@MainActor
private final class DeviceSession: ObservableObject {
    @Published var code: String?
    @Published var message = ""
    private var listener: NWListener?
    private var peer: NWConnection?
    private var expiry: Task<Void, Never>?

    func start(_ snapshot: PhoneLibrary.Snapshot, files: [String: URL]) {
        let passcode = String(Int.random(in: 100000...999999))
        let options = NWProtocolTLS.Options()
        let key = SHA256.hash(data: Data(passcode.utf8)).withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("moonlight-sync".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options.securityProtocolOptions, key as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(options.securityProtocolOptions, .AES_128_GCM_SHA256)
        do {
            let server = try NWListener(using: NWParameters(tls: options))
            listener = server
            server.service = .init(name: "Moonlight " + String(Int.random(in: 100...999)), type: "_moonlight-sync._tcp")
            server.stateUpdateHandler = { [weak self, weak server] state in
                if case .failed(let error) = state {
                    Task { @MainActor in
                        guard let self, self.listener === server else { return }
                        self.stop(error.localizedDescription)
                    }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] socket in
                Task { @MainActor in
                    guard let self, let server, self.listener === server, self.peer == nil else { socket.cancel(); return }
                    self.peer = socket
                    server.cancel()
                    self.expiry?.cancel()
                    self.message = "Connected. Keep this window open during transfer."
                    socket.start(queue: .global(qos: .utility))
                    do {
                        try await PhoneChannel(socket: socket).serve(snapshot, files: files)
                        if self.peer === socket { self.stop("Transfer complete.") }
                    } catch {
                        if self.peer === socket { self.stop("Transfer stopped. Start a new session to resume.") }
                    }
                }
            }
            code = passcode
            message = "Enter this code on your device within five minutes."
            server.start(queue: .main)
            expiry = Task {
                try? await Task.sleep(for: .seconds(300))
                if !Task.isCancelled { self.stop("Pairing expired.") }
            }
        } catch { stop(error.localizedDescription) }
    }

    func stop(_ status: String = "") {
        expiry?.cancel()
        peer?.cancel()
        listener?.cancel()
        peer = nil
        listener = nil
        code = nil
        message = status
    }
}

struct DeviceTransferView: View {
    let database: DatabaseManager
    @StateObject private var session = DeviceSession()
    @State private var library: PhoneLibrary?
    @State private var category = "Playlists"
    @State private var selected = Set<String>()
    @State private var all = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sync music to a device").font(.title2.bold())
            if let library {
                let selection = library.snapshot(selected, all: all)
                let bytes = selection.tracks.reduce(Int64(0)) { $0 + $1.byteCount }
                Text("Choose music to keep on your iPhone or iPad. Files outside this selection can be removed from its synced folder after confirmation. Manual imports stay on the device.")
                Group {
                    Toggle("All supported music", isOn: $all)
                    Picker("Browse", selection: $category) {
                        ForEach(["Playlists", "Albums", "Artists"], id: \.self) { Text($0) }
                    }.pickerStyle(.segmented)
                    List(library.groups[category] ?? []) { choice in
                        Toggle(choice.name, isOn: Binding(get: { all || selected.contains(choice.id) }, set: {
                            if $0 { selected.insert(choice.id) } else { selected.remove(choice.id) }
                        })).disabled(all)
                    }
                }.disabled(session.code != nil)
                Text("\(selection.tracks.count) tracks · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                if let code = session.code {
                    Text(code).font(.largeTitle.monospacedDigit())
                    Button("Stop Sharing") { session.stop() }
                } else {
                    Button("Start Sharing") { session.start(selection, files: library.files) }
                        .disabled(selection.tracks.isEmpty)
                }
            } else if session.message.isEmpty { ProgressView("Reading library…") }
            Text(session.message).foregroundStyle(.secondary)
        }
        .padding(24)
        .task {
            let db = database
            do { library = try await Task.detached(priority: .utility) { try PhoneLibrary.read(db) }.value }
            catch { session.message = error.localizedDescription }
        }
        .onDisappear { session.stop() }
    }
}
