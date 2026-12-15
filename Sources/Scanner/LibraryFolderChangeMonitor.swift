// LibraryFolderChangeMonitor.swift
//
// Watches the user's music folders on the Mac and notices when files are added, changed or
// removed. When something changes it tells the app which folder changed so the library can be
// updated automatically, without a full rescan.

import CoreServices
import Foundation
import GRDB

@MainActor
final class LibraryFolderChangeMonitor {
    // Foundation can abbreviate /private/var to /var, unlike FSEvents and directory enumeration.
    nonisolated static func canonicalDirectory(_ url: URL) -> URL {
        guard let path = realpath(url.path, nil) else { return url }
        defer { free(path) }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
    }

    nonisolated static func affectsContents(_ flags: UInt32) -> Bool {
        let changes = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
            kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified |
            kFSEventStreamEventFlagItemCloned
        return flags & UInt32(changes) != 0
    }

    typealias Scan = (URL, Int64, ScanChanges?, @escaping (Bool) -> Void) -> Void
    private var watches: [Int64: Watch] = [:]

    func start(folders: [(url: URL, id: Int64)], db: DatabaseManager,
               resetID: Int64? = nil, scan: @escaping Scan) {
        watches = watches.filter { id, watch in
            id != resetID && watch.healthy && folders.contains { $0.id == id && $0.url == watch.root }
                && watch.isMounted
        }
        for folder in folders where watches[folder.id] == nil {
            let watch = Watch(root: folder.url, id: folder.id, db: db, scan: scan)
            watches[folder.id] = watch
            watch.start(reset: folder.id == resetID)
        }
    }

    @MainActor
    private final class Watch {
        let root: URL
        let id: Int64
        let db: DatabaseManager
        let scan: Scan
        var stream: FSEventStreamRef?
        var rootParts: [String] = []
        var device: dev_t?
        var isMounted: Bool {
            var info = stat()
            return stat(root.path, &info) == 0 && info.st_dev == device
        }
        var volume: URL?
        var key: String?
        var lastID: UInt64 = 0
        var pending = ScanChanges()
        var needsBaseline = false
        var busy = false
        var healthy = false
        var debounce: Task<Void, Never>?

        init(root: URL, id: Int64, db: DatabaseManager, scan: @escaping Scan) {
            self.root = root
            self.id = id
            self.db = db
            self.scan = scan
        }

        func start(reset: Bool) {
            // Start the stream before enumerating so changes during a baseline aren't lost.
            healthy = startStream(reset: reset)
            if !healthy || needsBaseline {
                needsBaseline = true
                flush()
            }
        }

        func startStream(reset: Bool) -> Bool {
            var info = stat()
            guard stat(root.path, &info) == 0,
                  let values = try? root.resourceValues(forKeys: [.volumeURLKey, .volumeIsLocalKey]),
                  values.volumeIsLocal == true, let mount = values.volume,
                  let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return false }
            device = info.st_dev
            volume = mount
            rootParts = LibraryFolderChangeMonitor.canonicalDirectory(root).pathComponents
            let relative = rootParts.dropFirst(mount.pathComponents.count).joined(separator: "/")
            let history = CFUUIDCreateString(nil, uuid) as String
            let setting = "scan.cursor.\(id).\(history).\(root.path)"
            key = setting
            let stored = try? db.read { db in
                try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = ?", arguments: [setting])
            }
            let current = FSEventsGetLastEventIdForDeviceBeforeTime(info.st_dev, Date().timeIntervalSince1970)
            if !reset, let cursor = stored.flatMap(UInt64.init), cursor > 0, cursor <= max(current, FSEventsGetCurrentEventId()) {
                lastID = cursor
            } else {
                needsBaseline = true
                lastID = current
            }
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil, release: nil, copyDescription: nil
            )
            let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
            guard let stream = FSEventStreamCreateRelativeToDevice(
                nil, { _, info, count, paths, flags, ids in
                    guard let info else { return }
                    let watch = Unmanaged<Watch>.fromOpaque(info).takeUnretainedValue()
                    let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                    MainActor.assumeIsolated {
                        for index in 0..<count {
                            watch.receive(String(cString: names[index]), flags[index], ids[index])
                        }
                        watch.schedule()
                    }
                }, &context, info.st_dev, [relative] as CFArray,
                lastID == 0 ? UInt64(kFSEventStreamEventIdSinceNow) : lastID, 1, UInt32(flags)
            ) else { return false }
            self.stream = stream
            FSEventStreamSetDispatchQueue(stream, .main)
            return FSEventStreamStart(stream)
        }

        func receive(_ path: String, _ flags: UInt32, _ eventID: UInt64) {
            func has(_ flag: Int) -> Bool { flags & UInt32(flag) != 0 }
            if has(kFSEventStreamEventFlagHistoryDone) {
                PlaybackTrace.mark("history replay complete folder=\(id) files=\(pending.files.count) directories=\(pending.directories.count) recovery=\(needsBaseline)")
                return
            }
            if has(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUnmount |
                   kFSEventStreamEventFlagEventIdsWrapped) {
                healthy = false
                needsBaseline = true
                return
            }
            lastID = max(lastID, eventID)
            if has(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagKernelDropped |
                   kFSEventStreamEventFlagUserDropped) {
                needsBaseline = true
                return
            }
            guard !needsBaseline, let volume else { return }
            // Opening audio can update extended attributes on thousands of files.
            if has(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsDir)
                && !LibraryFolderChangeMonitor.affectsContents(flags) {
                return
            }
            let directory = has(kFSEventStreamEventFlagItemIsDir)
            let url = volume.appendingPathComponent(path, isDirectory: directory)
            guard url.pathComponents.starts(with: rootParts) else {
                needsBaseline = true
                return
            }
            guard !url.pathComponents.dropFirst(rootParts.count).contains(where: { $0.hasPrefix(".") })
            else { return }
            if has(kFSEventStreamEventFlagItemIsSymlink) { return }
            if !directory && !has(kFSEventStreamEventFlagItemIsFile) {
                needsBaseline = true
                return
            }
            if let album = ArtworkExtractor.affectedAlbumDirectory(for: url),
               album.pathComponents.starts(with: rootParts) {
                pending.artworkDirectories.insert(album)
            }
            if directory {
                if has(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
                       kFSEventStreamEventFlagItemRenamed) {
                    pending.directories.insert(url)
                }
            } else if MetadataExtractor.supportedExtensions.contains(url.pathExtension.lowercased()) {
                pending.files.insert(url)
            }
            if pending.files.count + pending.directories.count + pending.artworkDirectories.count > 512 {
                needsBaseline = true
            }
        }

        func schedule() {
            guard debounce == nil, !busy else { return }
            debounce = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.debounce = nil
                self?.flush()
            }
        }

        func flush() {
            guard !busy else { return }
            let cursor = lastID
            let changes = needsBaseline ? nil : pending
            needsBaseline = false
            pending = ScanChanges()
            if changes?.isEmpty == true {
                save(cursor)
                return
            }
            busy = true
            scan(root, id, changes) { [weak self] success in
                guard let self else { return }
                busy = false
                if success {
                    save(cursor)
                } else {
                    healthy = false
                    needsBaseline = true
                }
                if lastID != cursor || !pending.isEmpty || (success && needsBaseline) { schedule() }
            }
        }

        func save(_ cursor: UInt64) {
            guard healthy, let key, cursor > 0 else { return }
            do {
                try db.write { db in
                    try db.execute(sql: "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)",
                                   arguments: [key, String(cursor)])
                }
            } catch {
                healthy = false
            }
        }

        isolated deinit {
            debounce?.cancel()
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
        }
    }
}
