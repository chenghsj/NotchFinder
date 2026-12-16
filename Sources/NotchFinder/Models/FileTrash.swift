import Darwin
import Foundation

enum FileTrash: Sendable {
    case system
    case isolated(URL)

    private static let originsLock = NSLock()
    private static let originCleanupInterval = 500
    // File identity keys begin with a device number. Keep paths readable by older releases.
    private static let trashDirectoriesKey = "NotchFinder.trashDirectories"

    static let current: Self = {
        let environment = ProcessInfo.processInfo.environment
        if environment["NOTCH_FINDER_TEST_ISOLATE_TRASH"] == "1",
           let data = environment["NOTCH_FINDER_TEST_DATA_DIR"] {
            let dataDirectory = URL(filePath: data, directoryHint: .isDirectory)
            let trash = dataDirectory.deletingLastPathComponent().appending(path: "Trash", directoryHint: .isDirectory)
            if environment["NOTCH_FINDER_TEST_TRASH_DIR"] == trash.path { return .isolated(trash) }
            return .isolated(dataDirectory.appending(path: "Trash", directoryHint: .isDirectory))
        }
        return .system
    }()

    var directory: URL? {
        switch self {
        case .system: FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first
        case .isolated(let directory): directory
        }
    }

    // The app uses its configured Trash. Tests can supply a separate, isolated
    // Trash root to the same path-based removal operations.
    private static func originStore(forTrashRoot root: URL) -> Self {
        current.directory?.standardizedFileURL.path == root.standardizedFileURL.path ? current : .isolated(root)
    }

    private var originsURL: URL {
        switch self {
        case .system:
            if let testDirectory = ProcessInfo.processInfo.environment["NOTCH_FINDER_TEST_DATA_DIR"] {
                return URL(filePath: testDirectory, directoryHint: .isDirectory).appending(path: "TrashOrigins.plist")
            }
            return URL.applicationSupportDirectory
                .appending(path: ClipboardHistoryStore.supportFolderName, directoryHint: .isDirectory)
                .appending(path: "TrashOrigins.plist")
        case .isolated(let directory):
            return directory.deletingLastPathComponent().appending(path: ".notchfinder-trash-origins.plist")
        }
    }

    struct OriginKeys {
        let entry: String
        let legacy: String?

        init(name: String, info: stat) {
            let identity = "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
            entry = identity + "/" + name
            legacy = info.st_mode & S_IFMT == S_IFDIR || info.st_nlink == 1 ? identity : nil
        }
    }

    static func originKeys(for item: URL) -> OriginKeys? {
        var info = stat()
        let ok = item.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }
        guard ok else { return nil }
        return OriginKeys(name: item.lastPathComponent, info: info)
    }

    fileprivate struct Origin: Equatable, Sendable {
        let path: String
        let trashDirectory: String?
    }

    struct OriginIndex {
        fileprivate let records: [String: Origin]

        func originalURL(for item: URL) -> URL? {
            guard let keys = FileTrash.originKeys(for: item) else { return nil }
            return originalURL(for: item, keys: keys)
        }

        func originalURL(for item: URL, keys: OriginKeys) -> URL? {
            guard let origin = records[keys.entry] ?? keys.legacy.flatMap({ records[$0] }),
                  origin.path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: origin.path, isDirectory: item.hasDirectoryPath)
        }
    }

    func originIndex() -> OriginIndex {
        Self.originsLock.withLock { OriginIndex(records: loadOrigins()) }
    }

    func originalURL(for item: URL) -> URL? { originIndex().originalURL(for: item) }

    struct Restorations {
        fileprivate let origins: OriginIndex
        fileprivate var restored: [OriginKeys] = []

        // Undo already knows the destination, even if the origin index is missing.
        mutating func restore<T>(_ item: URL, to knownDestination: URL? = nil,
                                 move: (URL) throws -> T) throws -> T {
            let keys = FileTrash.originKeys(for: item)
            guard let destination = knownDestination ?? keys.flatMap({ origins.originalURL(for: item, keys: $0) }) else {
                throw LocalFileOperations.Failure(L10n.text("找不到「%@」原本的位置", item.lastPathComponent))
            }
            let result = try move(destination)
            if let keys { restored.append(keys) }
            return result
        }
    }

    // Read once per batch. Moves can succeed independently, including when the
    // caller ultimately throws a partial failure.
    func restoring<T>(_ work: (inout Restorations) throws -> T) rethrows -> T {
        var batch = Restorations(origins: originIndex())
        defer { forgetOrigins(batch.restored, matching: batch.origins) }
        return try work(&batch)
    }

    static func trackingRemoval(_ request: TrashRemovalRequest, in descriptor: Int32, isTrashRoot: Bool,
                                _ remove: () throws -> Void) rethrows {
        guard isTrashRoot else { return try remove() }
        let trash = originStore(forTrashRoot: request.directory)
        let origins = trash.originIndex()
        defer { trash.forgetRemovedOrigins(request.items, in: descriptor, matching: origins) }
        try remove()
    }

    // Recheck the pinned directory even after partial failure or an authorization retry.
    private func forgetRemovedOrigins(_ items: [TrashRemovalRequest.Item], in descriptor: Int32, matching snapshot: OriginIndex) {
        guard !snapshot.records.isEmpty else { return }
        let removed = items.compactMap { item -> OriginKeys? in
            let keys = item.originKeys
            guard snapshot.records[keys.entry] != nil || keys.legacy.flatMap({ snapshot.records[$0] }) != nil else {
                return nil
            }
            var info = stat()
            guard fstatat(descriptor, item.name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { return nil }
            return keys
        }
        forgetOrigins(removed, matching: snapshot)
    }

    private func forgetOrigins(_ removed: [OriginKeys], matching snapshot: OriginIndex) {
        guard !removed.isEmpty, !snapshot.records.isEmpty else { return }
        Self.originsLock.withLock {
            var origins = loadOrigins()
            let originalCount = origins.count
            for keys in removed {
                for key in [keys.entry, keys.legacy].compactMap({ $0 }) {
                    if origins[key] == snapshot.records[key] {
                        origins.removeValue(forKey: key)
                    }
                }
            }
            if origins.count != originalCount { saveOrigins(origins) }
        }
    }

    private func recordOrigin(_ originalPath: String, for trashedItem: URL) {
        guard let keys = Self.originKeys(for: trashedItem) else { return }
        let key = keys.entry
        Self.originsLock.withLock {
            var origins = loadOrigins()
            if let legacy = keys.legacy { origins.removeValue(forKey: legacy) }
            let parent = trashedItem.deletingLastPathComponent().standardizedFileURL
            origins[key] = Origin(path: originalPath, trashDirectory: parent.path)
            // Prune only records from this accessible trash directory and device.
            // Other volumes may be offline, and legacy records have no directory provenance.
            if origins.count.isMultiple(of: Self.originCleanupInterval),
               let items = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil),
               let device = key.split(separator: ":", maxSplits: 1).first {
                let keys = items.compactMap { Self.originKeys(for: $0)?.entry }
                let prefix = String(device) + ":"
                if keys.count == items.count {
                    let existing = Set(keys)
                    origins = origins.filter { id, origin in
                        id == key || origin.trashDirectory != parent.path || !id.hasPrefix(prefix) || existing.contains(id)
                    }
                }
            }
            saveOrigins(origins)
        }
    }

    private func loadOrigins() -> [String: Origin] {
        guard let data = try? Data(contentsOf: originsURL),
              var paths = try? PropertyListDecoder().decode([String: String].self, from: data) else { return [:] }
        // Directory provenance is optional. Losing it only postpones stale-record cleanup.
        let directories = paths.removeValue(forKey: Self.trashDirectoriesKey).flatMap {
            try? JSONDecoder().decode([String: String].self, from: Data($0.utf8))
        } ?? [:]
        return paths.reduce(into: [:]) { records, pair in
            records[pair.key] = Origin(path: pair.value, trashDirectory: directories[pair.key])
        }
    }

    private func saveOrigins(_ origins: [String: Origin]) {
        let url = originsURL
        if origins.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        var paths = origins.mapValues(\.path)
        let directories = origins.compactMapValues(\.trashDirectory)
        if !directories.isEmpty, let metadata = try? JSONEncoder().encode(directories) {
            paths[Self.trashDirectoriesKey] = String(decoding: metadata, as: UTF8.self)
        }
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        if let data = try? encoder.encode(paths) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func move(_ item: URL) throws -> URL {
        let parent = item.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let originalPath = parent.appendingPathComponent(item.lastPathComponent, isDirectory: item.hasDirectoryPath).path
        let trashed: URL
        switch self {
        case .system:
            var result: NSURL?
            try FileManager.default.trashItem(at: item, resultingItemURL: &result)
            guard let result else {
                throw LocalFileOperations.Failure(L10n.text("「%@」已移到垃圾桶，但無法取得其位置", item.lastPathComponent))
            }
            trashed = result as URL
        case .isolated(let directory):
            let name = item.lastPathComponent
            var number = 1
            while true {
                let candidate = number == 1 ? name : LocalFileOperations.duplicateName(for: name, number: number)
                let target = directory.appendingPathComponent(candidate, isDirectory: item.hasDirectoryPath)
                do {
                    try FileManager.default.moveItem(at: item, to: target)
                    trashed = target
                    break
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    number += 1
                }
            }
        }
        recordOrigin(originalPath, for: trashed)
        return trashed
    }
}
