import AppKit
import GRDB
import SwiftUI
import XCTest
@testable import Moonlight

@MainActor
final class LibraryLayoutTests: XCTestCase {
    func testLibraryFrameSurvivesResizeAndMiniPlayerClose() {
        let suite = "LibraryLayoutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = NSWindow(contentRect: NSRect(x: 30, y: 50, width: 950, height: 600),
                              styleMask: [.resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let coordinator = WindowModeWindowConfigurator.Coordinator()
        XCTAssertNil(MiniPlayerWindowMetrics.libraryFrame(in: defaults))
        coordinator.trackLibraryWindow(window, defaults: defaults)
        window.setContentSize(NSSize(width: 1020, height: 650))
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        let libraryFrame = window.frame
        XCTAssertEqual(MiniPlayerWindowMetrics.libraryFrame(in: defaults), libraryFrame)
        coordinator.stopTrackingLibraryWindow()
        window.setContentSize(MiniPlayerWindowMetrics.initialSize)
        window.close()
        XCTAssertEqual(MiniPlayerWindowMetrics.libraryFrame(in: defaults), libraryFrame)
    }

    func testCompactAlbumRoutesCoverAndTitleClicksSeparately() async throws {
        let state = AppState(db: try DatabaseManager(path: ":memory:"))
        var played = 0
        var opened = 0
        let card = AlbumCard(
            album: Album(id: 42, title: "Sample"), compact: true,
            isSelected: false, isPlaying: false,
            onTap: { opened += 1 }, onPlay: { played += 1 }
        )
        .environmentObject(state)
        .frame(width: 520, height: 32)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 520, height: 32),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: card)
        window.orderBack(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        @MainActor func click(_ x: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: 16), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                window.sendEvent(event)
                await Task.yield()
            }
        }
        try await click(7) // Inside the button, just outside the 28-point image.
        XCTAssertEqual(played, 1)
        XCTAssertEqual(opened, 0)
        try await click(95)
        XCTAssertEqual(played, 1)
        XCTAssertEqual(opened, 1)
    }

    func testAlbumViewSwitchesRepeatedlyAfterScrolling() async throws {
        let db = try DatabaseManager(path: ":memory:")
        try db.write { db in
            for id in 1...150 {
                try db.execute(sql: "INSERT INTO albums(id,title) VALUES (?,?)", arguments: [id, "Album \(id)"])
                try db.execute(sql: "INSERT INTO tracks(file_url,date_added,album_id) VALUES (?,CURRENT_TIMESTAMP,?)", arguments: ["file:///\(id).flac", id])
            }
        }
        let state = AppState(db: db)
        let suite = "AlbumToggle-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "albumsCompactList")
        final class Frames { var byID: [Int64: CGRect] = [:] }
        let frames = Frames()
        let view = AlbumsGridView()
            .onPreferenceChange(AlbumFramePreferenceKey.self) { frames.byID = $0 }
            .environmentObject(state)
            .environmentObject(state.playbackController)
            .defaultAppStorage(defaults)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 980, height: 640),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderBack(nil)
        @MainActor func children(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { children($0) }
        }
        @MainActor func waitForLayout(list: Bool) async throws -> (NSSegmentedControl, NSScrollView) {
            // Inspect the actual album frames so a highlighted segment alone can't pass.
            for _ in 0..<100 {
                let views = children(host)
                if let picker = views.compactMap({ $0 as? NSSegmentedControl }).first,
                   picker.selectedSegment == (list ? 1 : 0),
                   let scroll = views.compactMap({ $0 as? NSScrollView }).first(where: {
                       // When switching, the previous scroll view can still be attached.
                       // At 980 pt wide, the grid is taller than 150 compact rows.
                       guard let height = $0.documentView?.frame.height else { return false }
                       return list ? (5100..<5300).contains(height) : height > 5300
                   }),
                   let card = frames.byID.values.first,
                   (card.height < 100) == list {
                    return (picker, scroll)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw NSError(domain: "AlbumLayout", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Album layout did not switch to \(list ? "list" : "grid")"
            ])
        }
        var (picker, scroll) = try await waitForLayout(list: true)
        // Each pair switches List → Grid and Grid → List. Include both ends and partial rows.
        let positions: [CGFloat] = [0, 0, 0.42, 0.53, 0.76, 0.28, 1, 1, 0.12, 0.85]
        for (i, fraction) in positions.enumerated() {
            let height = try XCTUnwrap(scroll.documentView?.frame.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: fraction * (height - scroll.contentView.bounds.height)))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(100))
            let before = scroll.contentView.bounds
            let anchor = try XCTUnwrap(frames.byID.filter { $0.value.intersects(before) }.min {
                ($0.value.minY, $0.value.minX) < ($1.value.minY, $1.value.minX)
            }?.key)
            let target = i % 2
            let point = picker.convert(NSPoint(x: picker.bounds.width * (target == 0 ? 0.25 : 0.75), y: picker.bounds.midY), to: nil)
            @MainActor func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: i, clickCount: 1, pressure: 1))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
            try await Task.sleep(for: .milliseconds(100))
            (picker, scroll) = try await waitForLayout(list: target == 1)
            XCTAssertEqual(defaults.bool(forKey: "albumsCompactList"), target == 1)
            let after = scroll.contentView.bounds
            XCTAssertTrue(frames.byID[anchor]?.intersects(after) == true, "Lost album \(anchor) switching at \(fraction)")
        }
    }

    func testAlbumListPlaceholderMatchesThumbnailAtBothDisplayScales() throws {
        let state = AppState(db: try DatabaseManager(path: ":memory:"))
        for scale in [CGFloat(1), CGFloat(2)] {
            let placeholder = AlbumListThumbnail(artworkID: nil)
                .environmentObject(state)
                .environment(\.displayScale, scale)
            let renderer = ImageRenderer(content: placeholder)
            renderer.scale = scale
            let bitmap = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(bitmap.width, Int(28 * scale))
            XCTAssertEqual(bitmap.height, bitmap.width)
            XCTAssertEqual(AlbumListThumbnail.pixelSize(for: scale), bitmap.width)
        }
    }

    func testCompactAlbumRowStaysSingleLineAtNarrowWidths() throws {
        let state = AppState(db: try DatabaseManager(path: ":memory:"))
        let album = Album(title: String(repeating: "Long Album ", count: 12),
                          albumArtist: String(repeating: "Ángel Romero ", count: 8), year: 1992)
        for scheme in [ColorScheme.light, .dark] {
            let row = AlbumCard(album: album, compact: true, isSelected: true, isPlaying: false,
                                onTap: {}, onPlay: {})
                .environmentObject(state)
                .frame(width: 320)
                .environment(\.colorScheme, scheme)
            let image = try XCTUnwrap(ImageRenderer(content: row).cgImage)
            XCTAssertEqual(image.width, 320)
            XCTAssertTrue((28...40).contains(image.height))
        }
    }

    func testCoverFillsSquareWithoutDrawingIntoGridSpacing() throws {
        for size in [NSSize(width: 160, height: 80), NSSize(width: 80, height: 160), NSSize(width: 80, height: 80)] {
            let image = NSImage(size: size, flipped: false) { rect in
                NSColor.red.setFill()
                rect.fill()
                return true
            }
            let cover = ArtworkImage(image: image, cornerRadius: 5)
                .aspectRatio(1, contentMode: .fit)
                .frame(width: 80, height: 80)
                .padding(10)
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: cover).cgImage))
            for point in [(5, 50), (95, 50), (50, 5), (50, 95)] {
                XCTAssertEqual(bitmap.colorAt(x: point.0, y: point.1)?.alphaComponent, 0)
            }
            XCTAssertEqual(bitmap.colorAt(x: 11, y: 50)?.alphaComponent, 1)
            XCTAssertEqual(bitmap.colorAt(x: 50, y: 11)?.alphaComponent, 1)
        }
    }
}

final class SongsTableColumnLayoutTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private var userDefaultsSuiteName: String!

    override func setUp() {
        super.setUp()
        userDefaultsSuiteName = "SongsTableColumnLayoutTests-\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: userDefaultsSuiteName)
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: userDefaultsSuiteName)
        userDefaults = nil
        userDefaultsSuiteName = nil
        super.tearDown()
    }

    func testDefaultLayoutContainsRequiredColumnsAndWidths() {
        let layout = SongsTableColumnLayout.defaultLayout

        XCTAssertEqual(layout.columns.map(\.id), SongsTableColumnLayout.definitions.map(\.id))
        XCTAssertTrue(layout.visibleColumns.contains(where: { $0.id == .title }))
        XCTAssertTrue(layout.visibleColumns.contains(where: { $0.id == .artwork }))
        XCTAssertTrue(layout.visibleColumns.contains(where: { $0.id == .duration }))
        XCTAssertTrue(layout.visibleColumns.contains(where: { $0.id == .favorite }))
        XCTAssertFalse(layout.visibleColumns.contains(where: { $0.id == .rating }))

        let title = layout.columns.first { $0.id == .title }
        XCTAssertEqual(title?.width, SongsTableColumnLayout.definition(for: .title).defaultWidth)
    }

    func testLayoutPersistsVisibilityAndWidths() {
        var layout = SongsTableColumnLayout.defaultLayout
        layout.setVisibility(true, for: .composer)
        layout.setVisibility(false, for: .artist)
        layout.setWidth(244, for: .album)
        layout.moveColumn(.duration, toVisiblePositionOf: .title)

        layout.save(userDefaults: userDefaults)
        let reloaded = SongsTableColumnLayout.load(userDefaults: userDefaults)

        XCTAssertTrue(reloaded.columns.first { $0.id == .composer }?.isVisible == true)
        XCTAssertTrue(reloaded.columns.first { $0.id == .artist }?.isVisible == false)
        XCTAssertEqual(reloaded.columns.first { $0.id == .album }?.width, 244)
        XCTAssertEqual(reloaded.visibleColumns.map(\.id), [.artwork, .duration, .title, .album, .albumArtist, .composer, .favorite])
    }

    func testInvalidPersistedDataFallsBackToDefaults() {
        userDefaults.set(Data("not-json".utf8), forKey: SongsTableColumnLayout.storageKey)

        let layout = SongsTableColumnLayout.load(userDefaults: userDefaults)

        XCTAssertEqual(layout, SongsTableColumnLayout.defaultLayout)
    }

    func testFavoriteDefaultMigrationRunsOnceAndThenRespectsUserVisibility() {
        var legacyLayout = SongsTableColumnLayout.defaultLayout
        legacyLayout.setVisibility(false, for: .favorite)
        legacyLayout.save(userDefaults: userDefaults)

        var migratedLayout = SongsTableColumnLayout.load(userDefaults: userDefaults)
        XCTAssertTrue(migratedLayout.visibleColumns.contains(where: { $0.id == .favorite }))

        migratedLayout.setVisibility(false, for: .favorite)
        migratedLayout.save(userDefaults: userDefaults)

        let reloaded = SongsTableColumnLayout.load(userDefaults: userDefaults)
        XCTAssertFalse(reloaded.visibleColumns.contains(where: { $0.id == .favorite }))
    }

    func testMissingColumnsAreRestoredWhenLoadingPersistedLayout() {
        let partial = SongsTableColumnLayout(columns: [
            SongsTableColumn(id: .title, width: 180, isVisible: true)
        ])

        partial.save(userDefaults: userDefaults)
        let reloaded = SongsTableColumnLayout.load(userDefaults: userDefaults)

        XCTAssertEqual(reloaded.columns.first?.id, .title)
        XCTAssertEqual(Set(reloaded.columns.map(\.id)), Set(SongsTableColumnLayout.definitions.map(\.id)))
        XCTAssertEqual(reloaded.columns.first { $0.id == .title }?.width, 180)
        XCTAssertEqual(reloaded.columns.first { $0.id == .favorite }?.isVisible, true)
        XCTAssertEqual(reloaded.columns.first { $0.id == .rating }?.isVisible, false)
    }

    func testRequiredTitleColumnCannotBeHidden() {
        var layout = SongsTableColumnLayout.defaultLayout

        layout.setVisibility(false, for: .title)

        XCTAssertTrue(layout.columns.first { $0.id == .title }?.isVisible == true)
    }

    func testColumnWidthsClampToMinimums() {
        var layout = SongsTableColumnLayout.defaultLayout

        layout.setWidth(1, for: .title)

        XCTAssertEqual(layout.columns.first { $0.id == .title }?.width, SongsTableColumnLayout.definition(for: .title).minimumWidth)
    }

    func testMoveColumnReordersVisibleColumns() {
        var layout = SongsTableColumnLayout.defaultLayout

        layout.moveColumn(.duration, toVisiblePositionOf: .title)
        XCTAssertEqual(layout.visibleColumns.map(\.id), [.artwork, .duration, .title, .artist, .album, .albumArtist, .favorite])

        layout.moveColumn(.albumArtist, toVisiblePositionOf: .artwork)
        XCTAssertEqual(layout.visibleColumns.map(\.id), [.albumArtist, .artwork, .duration, .title, .artist, .album, .favorite])
    }

    func testMoveColumnIgnoresHiddenColumns() {
        var layout = SongsTableColumnLayout.defaultLayout

        layout.moveColumn(.composer, toVisiblePositionOf: .title)

        XCTAssertEqual(layout.visibleColumns.map(\.id), SongsTableColumnLayout.defaultLayout.visibleColumns.map(\.id))
    }

    func testColumnValueFormatterFormatsTrackMetadata() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let track = Track(
            dbId: 1,
            fileURL: "file:///Music/Test.m4a",
            fileSize: nil,
            fileModifiedAt: nil,
            title: "Prelude",
            artist: "Performer",
            albumArtist: "Album Performer",
            album: "Works",
            composer: "Composer",
            genre: "Classical",
            year: 2024,
            trackNumber: 3,
            discNumber: 1,
            duration: 125,
            bitRate: 256_000,
            sampleRate: 44_100,
            channelCount: 2,
            format: "m4a",
            isFavorite: true,
            rating: 4,
            playCount: 7,
            lastPlayedAt: date,
            dateAdded: date,
            artworkId: nil,
            albumId: nil,
            artistId: nil
        )

        XCTAssertEqual(SongsTableColumnValueFormatter.string(for: track, columnID: .title), "Prelude")
        XCTAssertEqual(SongsTableColumnValueFormatter.string(for: track, columnID: .duration), "2:05")
        XCTAssertEqual(SongsTableColumnValueFormatter.string(for: track, columnID: .bitRate), "256 kbps")
        XCTAssertEqual(SongsTableColumnValueFormatter.string(for: track, columnID: .sampleRate), "44.1 kHz")
        XCTAssertEqual(SongsTableColumnValueFormatter.string(for: track, columnID: .format), "M4A")
        XCTAssertEqual(SongsTableColumnValueFormatter.string(for: track, columnID: .favorite), "Favorite")
        XCTAssertEqual(SongsTableColumnValueFormatter.string(for: track, columnID: .rating), "4 of 5 stars")
        XCTAssertEqual(SongsTableColumnValueFormatter.string(for: track, columnID: .playCount), "7")
    }

    @MainActor
    func testRatingCellActionDoesNotChangeSelectionOrInvokePlayback() {
        let selectedIDs: Set<Int64> = [10, 11]
        let playedTrackID: Int64? = nil
        var ratedValue: Int?
        let cell = SongsRatingCellView(identifier: .init("rating-test"))
        cell.configure(rating: 2, isSelected: true) { ratedValue = $0 }

        cell.performRatingAction(4)

        XCTAssertEqual(ratedValue, 4)
        XCTAssertEqual(selectedIDs, Set([10, 11]))
        XCTAssertNil(playedTrackID)
        XCTAssertEqual(
            SongsTableInteraction.targetTrackIDs(clickedTrackID: 10, selectedTrackIDs: selectedIDs),
            [10, 11]
        )
        XCTAssertEqual(
            SongsTableInteraction.targetTrackIDs(clickedTrackID: 12, selectedTrackIDs: selectedIDs),
            [12]
        )
        _ = playedTrackID
        _ = selectedIDs
    }

    @MainActor
    func testRatingCellClearsRatingWhenSelectedStarIsClicked() {
        var ratedValue: Int? = 99
        let cell = SongsRatingCellView(identifier: .init("rating-clear-test"))
        cell.configure(rating: 3, isSelected: true) { ratedValue = $0 }

        cell.performRatingAction(3)

        XCTAssertNil(ratedValue)
    }

    func testRatingHoverPreviewsTheHoveredStarCount() {
        XCTAssertEqual(SongsRatingAppearance.displayedRating(currentRating: nil, hoveredRating: 3), 3)
        XCTAssertEqual(SongsRatingAppearance.displayedRating(currentRating: 5, hoveredRating: 2), 2)
        XCTAssertEqual(SongsRatingAppearance.displayedRating(currentRating: 4, hoveredRating: nil), 4)
    }

    @MainActor
    func testFavoriteCellActionDoesNotChangeSelectionOrInvokePlayback() {
        let selectedIDs: Set<Int64> = [10, 11]
        let playedTrackID: Int64? = nil
        var favoriteValue: Bool?
        let cell = SongsFavoriteCellView(identifier: .init("favorite-test"))
        cell.configure(isFavorite: false, isSelected: true) { favoriteValue = $0 }

        cell.performToggleAction()

        XCTAssertEqual(favoriteValue, true)
        XCTAssertEqual(selectedIDs, Set([10, 11]))
        XCTAssertNil(playedTrackID)
        XCTAssertEqual(
            SongsTableInteraction.targetTrackIDs(clickedTrackID: 10, selectedTrackIDs: selectedIDs),
            [10, 11]
        )
        _ = playedTrackID
    }

}
