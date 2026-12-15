// ArtworkView.swift
//
// Shows an album cover image anywhere in the app. It loads the picture from the library database
// in the background, keeps recently used images in memory so scrolling stays smooth, and shows a
// music-note placeholder while loading or when there is no artwork.

import SwiftUI
import AppKit
import GRDB

@MainActor
final class ArtworkImageCache {
    static let shared = ArtworkImageCache()
    // Keep compact rows from evicting the grid's larger covers.
    static let listThumbnails = ArtworkImageCache(byteLimit: 2 * 1024 * 1024, countLimit: 128)

    private let cache = NSCache<NSString, NSImage>()
    private var version: Int?

    init(byteLimit: Int = 256 * 1024 * 1024, countLimit: Int = 600) {
        cache.totalCostLimit = byteLimit
        cache.countLimit = countLimit
    }

    func image(for key: String, version: Int) -> NSImage? {
        if self.version != version {
            cache.removeAllObjects()
            self.version = version
        }
        return cache.object(forKey: key as NSString)
    }

    func set(_ image: NSImage, for key: String, version: Int) {
        guard self.version == version else { return }
        // ImageIO thumbnails have a point size equal to their pixel dimensions.
        let cost = Int(image.size.width * image.size.height) * 4
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }
}

struct ArtworkImage: View {
    let image: NSImage
    let cornerRadius: CGFloat

    var body: some View {
        // The container owns the bounds even when filling a square with a wide cover.
        Color.clear
            .overlay {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

struct ArtworkView: View {
    let albumId: Int64?
    var artworkId: Int64?
    var large: Bool = false
    var decodeMaxPixelSize: Int?
    var cornerRadius: CGFloat = 8
    var iconFont: Font = .title2
    var retainsPreviousImageWhileLoading = false
    var isListThumbnail = false

    private var imageCache: ArtworkImageCache {
        isListThumbnail ? .listThumbnails : .shared
    }

    @EnvironmentObject var appState: AppState
    @State private var image: NSImage?
    @State private var loadTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let image {
                ArtworkImage(image: image, cornerRadius: cornerRadius)
            } else {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Color.secondary.opacity(0.15))
                    .overlay(
                        Image(systemName: "music.note")
                            .font(iconFont)
                            .foregroundStyle(.secondary)
                    )
            }
        }
        .onAppear { startLoad() }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
            if isListThumbnail { image = nil }
        }
        .onChange(of: taskKey) { _, _ in startLoad(clearPrevious: true) }
    }

    private var taskKey: String {
        "\(artworkId.map(String.init) ?? albumId.map { "album-\($0)" } ?? "nil")-\(large)-\(decodeMaxPixelSize ?? 0)-\(appState.libraryVersion)"
    }

    @MainActor
    private func startLoad(clearPrevious: Bool = false) {
        loadTask?.cancel()
        loadTask = nil
        guard artworkId != nil || albumId != nil else {
            image = nil
            return
        }
        let key = taskKey
        let version = appState.libraryVersion
        if let cached = imageCache.image(for: key, version: version) {
            image = cached
            return
        }

        if clearPrevious && !retainsPreviousImageWhileLoading {
            image = nil
        }
        loadTask = Task { await load(key: key, version: version) }
    }

    @MainActor
    private func load(key: String, version: Int) async {
        guard !Task.isCancelled else { return }
        let albumId = albumId
        let artworkId = artworkId
        let dbManager = appState.db
        let column = large ? "data_large" : "data_small"
        let maxPixelSize = decodeMaxPixelSize
        let worker = Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard !Task.isCancelled else { return nil }
            let data = try? dbManager.read { db -> Data? in
                guard !Task.isCancelled else { return nil }
                let resolvedArtworkId: Int64?
                if let artworkId {
                    resolvedArtworkId = artworkId
                } else if let albumId {
                    resolvedArtworkId = try Album.fetchOne(db, key: albumId)?.artworkId
                } else {
                    resolvedArtworkId = nil
                }

                guard let resolvedArtworkId else { return nil }
                return try Data.fetchOne(
                    db,
                    sql: "SELECT \(column) FROM artwork WHERE id = ?",
                    arguments: [resolvedArtworkId]
                )
            }
            // Release the library queue before decoding, so other reads can proceed.
            guard let data, !Task.isCancelled else { return nil }
            return Artwork.image(from: data, maxPixelSize: maxPixelSize)
        }
        let loadedImage = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }

        guard !Task.isCancelled, version == appState.libraryVersion else { return }
        if let loadedImage {
            imageCache.set(loadedImage, for: key, version: version)
        }
        image = loadedImage
    }
}
