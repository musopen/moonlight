// MetadataEditingService.swift
//
// Saves changes the user makes to song details, such as title, artist, album or cover art, into
// the music files on the Mac. It backs up each file first, checks afterwards that only the
// intended details changed, and restores the backup if anything went wrong. The library database
// is then updated to match.

import AppKit
import Foundation
import GRDB

enum MetadataEditingError: LocalizedError {
    case unsupportedFormat(String)
    case missingFile(URL)
    case securityScopeDenied(URL)
    case changedDuringSave(URL)
    case restoreFailed(URL)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext):
            "Editing is not supported for .\(ext) files"
        case .missingFile(let url):
            "File does not exist: \(url.path)"
        case .securityScopeDenied(let url):
            "Moonlight does not have write access to \(url.path)"
        case .changedDuringSave(let url):
            "\(url.lastPathComponent) changed during the save. Reload the file and try again."
        case .restoreFailed(let url):
            "The file changed but the library could not be updated. The original is saved at \(url.path)."
        }
    }
}

actor MetadataEditingService {
    private let db: DatabaseManager
    private let bookmarkStore: FolderBookmarkStore

    init(db: DatabaseManager, bookmarkStore: FolderBookmarkStore) {
        self.db = db
        self.bookmarkStore = bookmarkStore
    }

    func loadValues(for tracks: [Track], fields: [EditableTagField] = EditableTagField.allCases) async -> [EditableTagField: MultiTagValue] {
        var valuesByField: [EditableTagField: [String?]] = [:]

        for track in tracks {
            guard let url = URL(string: track.fileURL) else { continue }
            let values = (try? await withScopedAccess(to: url) {
                try MetadataTagFileWriter.values(in: url, fields: fields)
            }) ?? [:]

            for field in fields {
                valuesByField[field, default: []].append(values[field])
            }
        }

        var result: [EditableTagField: MultiTagValue] = [:]
        for field in fields {
            let values = valuesByField[field, default: []]
            guard let first = values.first else {
                result[field] = .same(nil)
                continue
            }
            result[field] = values.allSatisfy { $0 == first } ? .same(first) : .mixed
        }
        return result
    }

    func loadArtwork(for track: Track?) async -> NSImage? {
        guard let track, let url = URL(string: track.fileURL) else { return nil }
        return try? await withScopedAccess(to: url) {
            MetadataTagFileWriter.artworkImage(in: url)
        }
    }

    func apply(_ patch: TagEditPatch, to tracks: [Track]) async -> [TagEditResult] {
        guard !patch.isEmpty else {
            return tracks.map { TagEditResult(fileURL: $0.fileURL, status: .skipped) }
        }

        var results: [TagEditResult] = []
        for track in tracks {
            guard let url = URL(string: track.fileURL) else {
                results.append(TagEditResult(fileURL: track.fileURL, status: .failed("Invalid file URL")))
                continue
            }

            do {
                try await apply(patch, to: url)
                results.append(TagEditResult(fileURL: track.fileURL, status: .saved))
            } catch {
                results.append(TagEditResult(fileURL: track.fileURL, status: .failed(error.localizedDescription)))
            }
        }

        return results
    }

    private func apply(_ patch: TagEditPatch, to url: URL) async throws {
        let ext = url.pathExtension.lowercased()
        guard MetadataExtractor.supportedExtensions.contains(ext) else {
            throw MetadataEditingError.unsupportedFormat(ext)
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MetadataEditingError.missingFile(url)
        }

        try await withScopedAccess(to: url) {
            let files = FileManager.default
            let directory = url.deletingLastPathComponent()
            let staged = directory.appendingPathComponent(".moonlight-\(UUID().uuidString).\(ext)")
            let backup = directory.appendingPathComponent(".moonlight-backup-\(UUID().uuidString).bak")
            let original = try FileVersion(url)
            defer { try? files.removeItem(at: staged) }
            try files.copyItem(at: url, to: staged)
            let before = try MetadataTagFileWriter.rawProperties(in: staged)
            try MetadataTagFileWriter.apply(patch, to: staged)
            let after = try MetadataTagFileWriter.rawProperties(in: staged)
            try MetadataTagFileWriter.verify(patch, url: staged, before: before, after: after)
            let meta = try await MetadataExtractor.extract(from: staged)
            let edited = try FileVersion(staged)
            try Task.checkCancellation()
            guard try FileVersion(url) == original else { throw MetadataEditingError.changedDuringSave(url) }
            _ = try files.replaceItemAt(url, withItemAt: staged, backupItemName: backup.lastPathComponent,
                                        options: [.withoutDeletingBackupItem, .usingNewMetadataOnly])
            do {
                try refreshDatabaseTrack(for: url, meta: meta, artworkEdit: patch.artwork)
                try? files.removeItem(at: backup)
            } catch {
                do {
                    // Do not undo an external editor's newer write.
                    guard try FileVersion(url) == edited else { throw MetadataEditingError.restoreFailed(backup) }
                    _ = try files.replaceItemAt(url, withItemAt: backup, options: .usingNewMetadataOnly)
                } catch {
                    throw MetadataEditingError.restoreFailed(backup)
                }
                throw error
            }
        }
    }

    private struct FileVersion: Equatable {
        let inode: NSNumber?
        let size: NSNumber?
        let modified: Date?

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            inode = attributes[.systemFileNumber] as? NSNumber
            size = attributes[.size] as? NSNumber
            modified = attributes[.modificationDate] as? Date
        }
    }

    private func refreshDatabaseTrack(for url: URL, meta: ExtractedMetadata, artworkEdit: ArtworkEdit) throws {
        let attrs = try? url.resourceValues(forKeys: [
            .fileSizeKey,
            .contentModificationDateKey,
            .fileResourceIdentifierKey,
            .documentIdentifierKey,
            .volumeUUIDStringKey
        ])
        let documentIdentifier = attrs?.documentIdentifier.flatMap { Int64(exactly: $0) }
        let artworkId: Int64?

        switch artworkEdit {
        case .unchanged:
            artworkId = nil
        case .remove:
            artworkId = -1
        case .replace:
            if let artworkData = meta.artworkData {
                artworkId = try ArtworkStore.store(sourceData: artworkData, sourceURL: nil, db: db) ?? -1
            } else {
                artworkId = -1
            }
        }

        try db.write { db in
            try db.execute(sql: """
                UPDATE tracks SET
                  file_size = ?,
                  file_modified_at = ?,
                  file_resource_identifier = ?,
                  document_identifier = ?,
                  volume_uuid = ?,
                  availability_status = 'available',
                  last_seen_at = ?,
                  missing_since = NULL,
                  title = ?,
                  artist = ?,
                  album_artist = ?,
                  album = ?,
                  composer = ?,
                  artist_sort = ?,
                  album_artist_sort = ?,
                  composer_sort = ?,
                  genre = ?,
                  year = ?,
                  track_number = ?,
                  disc_number = ?,
                  duration = ?,
                  bit_rate = ?,
                  sample_rate = ?,
                  channel_count = ?,
                  format = ?
                WHERE file_url = ?
            """, arguments: [
                attrs?.fileSize,
                attrs?.contentModificationDate,
                attrs?.fileResourceIdentifier as? Data,
                documentIdentifier,
                attrs?.volumeUUIDString,
                Date(),
                meta.title,
                meta.artist,
                meta.albumArtist,
                meta.album,
                meta.composer,
                meta.artistSort,
                meta.albumArtistSort,
                meta.composerSort,
                meta.genre,
                meta.year,
                meta.trackNumber,
                meta.discNumber,
                meta.duration,
                meta.bitRate,
                meta.sampleRate,
                meta.channelCount,
                meta.format,
                url.absoluteString
            ])

            guard db.changesCount == 1 else { throw MetadataEditingError.changedDuringSave(url) }
            if let artworkId {
                if artworkId > 0 {
                    try db.execute(sql: """
                        UPDATE tracks
                        SET artwork_id = ?, artwork_source_url = NULL,
                            artwork_source_file_size = NULL, artwork_source_modified_at = NULL
                        WHERE file_url = ?
                    """,
                                   arguments: [artworkId, url.absoluteString])
                } else {
                    try db.execute(sql: """
                        UPDATE tracks
                        SET artwork_id = NULL, artwork_source_url = NULL,
                            artwork_source_file_size = NULL, artwork_source_modified_at = NULL
                        WHERE file_url = ?
                    """,
                                   arguments: [url.absoluteString])
                }
            }
        }
    }

    private func withScopedAccess<T>(to fileURL: URL, _ body: () async throws -> T) async throws -> T {
        let scopedURL = await scopedFolderURL(for: fileURL) ?? fileURL
        let didStartAccess = scopedURL.startAccessingSecurityScopedResource()
        guard didStartAccess || FileManager.default.isWritableFile(atPath: fileURL.path) else {
            throw MetadataEditingError.securityScopeDenied(fileURL)
        }
        defer {
            if didStartAccess {
                scopedURL.stopAccessingSecurityScopedResource()
            }
        }
        return try await body()
    }

    private func scopedFolderURL(for fileURL: URL) async -> URL? {
        let folders = await bookmarkStore.resolvedFolders()
        return folders
            .map(\.url)
            .filter { fileURL.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/") }
            .max { $0.path.count < $1.path.count }
    }
}
