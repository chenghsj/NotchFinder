import Darwin
import Foundation

enum FileTrash: Sendable {
    case system
    case isolated(URL)

    private static let originsLock = NSLock()
    private static let maxRecordedOrigins = 500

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
    }

    func originKeys(for item: URL) -> OriginKeys? {
        var info = stat()
        let ok = item.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }
        guard ok else { return nil }
        let identity = "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
        let legacyIsUnambiguous = info.st_mode & S_IFMT == S_IFDIR || info.st_nlink == 1
        return OriginKeys(entry: identity + "/" + item.lastPathComponent,
                          legacy: legacyIsUnambiguous ? identity : nil)
    }

    func originalURL(for trashedItem: URL) -> URL? {
        guard let keys = originKeys(for: trashedItem) else { return nil }
        let path = Self.originsLock.withLock {
            let origins = loadOrigins()
            return origins[keys.entry] ?? keys.legacy.flatMap { origins[$0] }
        }
        guard let path, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: trashedItem.hasDirectoryPath)
    }

    func forgetOrigin(for keys: OriginKeys) {
        Self.originsLock.withLock {
            var origins = loadOrigins()
            origins.removeValue(forKey: keys.entry)
            if let legacy = keys.legacy { origins.removeValue(forKey: legacy) }
            saveOrigins(origins)
        }
    }

    private func recordOrigin(_ originalPath: String, for trashedItem: URL) {
        guard let keys = originKeys(for: trashedItem) else { return }
        let key = keys.entry
        Self.originsLock.withLock {
            var origins = loadOrigins()
            if let legacy = keys.legacy { origins.removeValue(forKey: legacy) }
            origins[key] = originalPath
            if origins.count > Self.maxRecordedOrigins, let trashDirectory = directory {
                let existingKeys = Set(
                    ((try? FileManager.default.contentsOfDirectory(at: trashDirectory, includingPropertiesForKeys: nil)) ?? [])
                        .compactMap(originKeys(for:))
                        .flatMap { [$0.entry, $0.legacy].compactMap { $0 } }
                )
                origins = origins.filter { existingKeys.contains($0.key) || $0.key == key }
                while origins.count > Self.maxRecordedOrigins, let victim = origins.keys.first(where: { $0 != key }) {
                    origins.removeValue(forKey: victim)
                }
            }
            saveOrigins(origins)
        }
    }

    private func loadOrigins() -> [String: String] {
        guard let data = try? Data(contentsOf: originsURL),
              let dictionary = try? PropertyListDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dictionary
    }

    private func saveOrigins(_ origins: [String: String]) {
        let url = originsURL
        if origins.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        if let data = try? encoder.encode(origins) {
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
