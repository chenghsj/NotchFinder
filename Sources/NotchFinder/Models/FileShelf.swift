import AppKit
import Observation

/// Holds references to files collected from different folders until they are dragged out together.
/// The files stay where they are.
@MainActor
@Observable
final class FileShelf {
    struct Item: Identifiable, Equatable, Sendable {
        let id: UUID
        fileprivate(set) var entry: FileEntry
        /// Finds the file again after it is renamed or moved.
        fileprivate var bookmark: Data?
        /// Tells the file apart from another one that takes over its path.
        fileprivate var fileID: FileID?
        fileprivate(set) var isAvailable = true

        var url: URL { entry.url }

        fileprivate func found(at url: URL) -> Self {
            var item = self
            item.entry = FileBrowser.readEntry(at: url)
            item.bookmark = (try? url.bookmarkData()) ?? bookmark
            item.fileID = FileID(at: url)
            item.isAvailable = true
            return item
        }
    }

    /// Identifies a file on its volume. The device number is left out because it can change when a drive is reconnected.
    fileprivate struct FileID: Equatable, Sendable {
        let inode: UInt64
        let createdSeconds: Int
        let createdNanoseconds: Int

        init?(at url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            inode = info.st_ino
            createdSeconds = info.st_birthtimespec.tv_sec
            createdNanoseconds = info.st_birthtimespec.tv_nsec
        }

        init?(stored: Any?) {
            guard let values = stored as? [NSNumber], values.count == 3 else { return nil }
            inode = values[0].uint64Value
            createdSeconds = values[1].intValue
            createdNanoseconds = values[2].intValue
        }

        var stored: [NSNumber] {
            [NSNumber(value: inode), NSNumber(value: createdSeconds), NSNumber(value: createdNanoseconds)]
        }

        /// Where the file is now on the volume that holds `url`. Nil when it is gone or the volume cannot look it up.
        func location(onVolumeOf url: URL) -> URL? {
            var volume = statfs()
            guard statfs(url.deletingLastPathComponent().path, &volume) == 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fsgetpath(&buffer, buffer.count, &volume.f_fsid, inode) > 0 else { return nil }
            let path = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            let found = URL(fileURLWithPath: path).standardizedFileURL
            // The volume can give the number to a new file after the old one is deleted.
            return FileID(at: found) == self ? found : nil
        }
    }

    private struct DropResult { let message: String? }

    private static let storageKey = "shelfItems"

    private(set) var items: [Item]
    var isVisible: Bool
    private(set) var isDropTarget = false
    // Several regions accept files, and entering one can overlap leaving another.
    @ObservationIgnored private var targetedRegions: Set<ObjectIdentifier> = []
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let trashPath: String?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// Where the dragged items were when the drag began.
    @ObservationIgnored private var dragged: [Item.ID: URL] = [:]
    @ObservationIgnored private var awaitingDrop: [Item.ID: URL] = [:]
    // A small file operation can finish before AppKit reports the end of the drag.
    @ObservationIgnored private var resultDuringDrag: DropResult?

    init(defaults: UserDefaults, trashDirectory: URL?) {
        self.defaults = defaults
        trashPath = trashDirectory?.resolvingSymlinksInPath().path
        let saved = defaults.array(forKey: Self.storageKey) as? [[String: Any]] ?? []
        let items: [Item] = saved.compactMap { value in
            guard let path = value["path"] as? String, path.hasPrefix("/") else { return nil }
            // Reading the file waits until the panel opens.
            let url = URL(fileURLWithPath: path, isDirectory: value["folder"] as? Bool ?? false)
            return Item(id: UUID(), entry: FileEntry(unreadItemAt: url), bookmark: value["bookmark"] as? Data,
                        fileID: FileID(stored: value["fileID"]))
        }
        self.items = items
        isVisible = !items.isEmpty
    }

    var hasMultipleAvailableItems: Bool { items.lazy.filter(\.isAvailable).prefix(2).count == 2 }

    func setDropTarget(_ targeted: Bool, region: ObjectIdentifier) {
        if targeted { targetedRegions.insert(region) } else { targetedRegions.remove(region) }
        if isDropTarget == targetedRegions.isEmpty { isDropTarget.toggle() }
    }

    func canAdd(_ urls: [URL]) -> Bool { !newItems(in: urls).isEmpty }

    @discardableResult
    func add(_ urls: [URL]) -> Task<Void, Never>? {
        let urls = newItems(in: urls)
        guard !urls.isEmpty else { return nil }
        isVisible = true
        return Task {
            let added = await Task.detached(priority: .userInitiated) {
                urls.filter(Self.exists).map { url in
                    Item(id: UUID(), entry: FileBrowser.readEntry(at: url), bookmark: try? url.bookmarkData(),
                         fileID: FileID(at: url))
                }
            }.value
            // Another drop may have added the same file in the meantime.
            let known = Set(items.map { FileBrowser.canonicalFolderPath($0.url) })
            let unique = added.filter { !known.contains(FileBrowser.canonicalFolderPath($0.url)) }
            guard !unique.isEmpty else { return }
            items += unique
            save()
        }
    }

    func remove(_ ids: Set<Item.ID>) {
        guard items.contains(where: { ids.contains($0.id) }) else { return }
        items.removeAll { ids.contains($0.id) }
        save()
    }

    func removeAll() { remove(Set(items.map(\.id))) }

    func panelDidHide() {
        if items.isEmpty { isVisible = false }
    }

    /// Follows files that moved, and marks those that are missing or in the Trash.
    func refresh() {
        guard !items.isEmpty else { return }
        refreshTask?.cancel()
        let snapshot = items
        refreshTask = Task { [trashPath] in
            let current = await Task.detached(priority: .userInitiated) {
                Dictionary(uniqueKeysWithValues: snapshot.map { ($0.id, Self.locate($0, trashPath: trashPath)) })
            }.value
            guard !Task.isCancelled else { return }
            apply(current)
        }
    }

    // MARK: - Dragging Out

    /// The current locations of the items to drag. Unavailable items stay on the shelf.
    func beginDrag(_ ids: Set<Item.ID>) -> [URL] {
        let located = items.filter { ids.contains($0.id) }.map { Self.locate($0, trashPath: trashPath) }
        apply(Dictionary(uniqueKeysWithValues: located.map { ($0.id, $0) }))
        let available = located.filter(\.isAvailable)
        dragged = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0.url) })
        resultDuringDrag = nil
        return available.map(\.url)
    }

    /// Items leave the shelf once they are delivered. Linking to a file, such as when tagging it, keeps it on the shelf.
    func endDrag(_ operation: NSDragOperation, isUpdatingFiles: Bool) {
        let dropped = dragged
        dragged = [:]
        defer { resultDuringDrag = nil }
        guard !operation.isEmpty, operation != .link else { return }
        if isUpdatingFiles {
            awaitingDrop.merge(dropped) { $1 }
        } else {
            removeDelivered(dropped, message: resultDuringDrag?.message)
        }
    }

    func fileOperationDidFinish(message: String?) {
        if !dragged.isEmpty { resultDuringDrag = DropResult(message: message) }
        let dropped = awaitingDrop
        awaitingDrop = [:]
        removeDelivered(dropped, message: message)
        refresh()
    }

    private func removeDelivered(_ dropped: [Item.ID: URL], message: String?) {
        // After a failure, keep the items that never left their folder so the user can try again.
        let delivered = message == nil ? dropped : dropped.filter { !Self.exists($0.value) }
        remove(Set(delivered.keys))
    }

    // MARK: - Locating Files

    private func newItems(in urls: [URL]) -> [URL] {
        var seen = Set(items.map { FileBrowser.canonicalFolderPath($0.url) })
        return urls.compactMap { url in
            // Finder can put file reference URLs on the drag pasteboard.
            let url = ((url as NSURL).filePathURL ?? url).standardizedFileURL
            guard !Self.isInTrash(url, trashPath: trashPath),
                  seen.insert(FileBrowser.canonicalFolderPath(url)).inserted else { return nil }
            return url
        }
    }

    private func apply(_ current: [Item.ID: Item]) {
        let updated = items.map { current[$0.id] ?? $0 }
        guard updated != items else { return }
        items = updated
        save()
    }

    private func save() {
        guard !items.isEmpty else {
            defaults.removeObject(forKey: Self.storageKey)
            return
        }
        defaults.set(items.map { item in
            var value: [String: Any] = ["path": item.url.path, "folder": item.entry.isFolder]
            value["bookmark"] = item.bookmark
            value["fileID"] = item.fileID?.stored
            return value
        }, forKey: Self.storageKey)
    }

    private nonisolated static func locate(_ item: Item, trashPath: String?) -> Item {
        var item = item
        if let current = FileID(at: item.url) {
            if let original = item.fileID, original != current,
               let moved = original.location(onVolumeOf: item.url),
               isReplaced(item.url, movedTo: moved, trashPath: trashPath) {
                return item.found(at: moved)
            }
            // Saving a document often replaces its file, so the path still leads to the right one.
            var url = item.url
            url.removeAllCachedResourceValues()
            item.entry = FileBrowser.readEntry(at: url)
            item.fileID = current
            item.isAvailable = true
            return item
        }
        var isStale = false
        guard let bookmark = item.bookmark,
              let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 bookmarkDataIsStale: &isStale).standardizedFileURL,
              exists(url), !isInTrash(url, trashPath: trashPath) else {
            // The file can come back, for example after Undo or when its drive is connected again.
            item.isAvailable = false
            return item
        }
        return item.found(at: url)
    }

    /// Whether the collected file now lives in another folder while a different file uses its old path.
    /// An original left in the same folder is usually the backup an editor made when it saved a new version.
    private nonisolated static func isReplaced(_ url: URL, movedTo moved: URL, trashPath: String?) -> Bool {
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        return moved.deletingLastPathComponent().resolvingSymlinksInPath().path != folder
            && !isInTrash(moved, trashPath: trashPath)
    }

    private nonisolated static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private nonisolated static func isInTrash(_ url: URL, trashPath: String?) -> Bool {
        // Other volumes keep their Trash in .Trashes.
        if url.pathComponents.contains(".Trash") || url.pathComponents.contains(".Trashes") { return true }
        guard let trashPath else { return false }
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        return parent == trashPath || parent.hasPrefix(trashPath + "/")
    }
}
