import Darwin
import Foundation

struct FileReversal: Sendable {
    private enum Action: Sendable {
        case move(to: URL)
        case trash(emptyFolderOnly: Bool, unlockOwned: Bool, location: FileTrash)
        case restore(to: URL, emptyFolderOnly: Bool, unlockOwned: Bool, location: FileTrash)
        /// Turns the tags this operation left on the file back into the earlier ones.
        case setTags([FileTag], replacing: [FileTag])
    }

    struct MissingItem: LocalizedError {
        let errorDescription: String?

        init(_ url: URL) {
            errorDescription = L10n.text("「%@」已移動、刪除或替換", url.lastPathComponent)
        }
    }

    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        private let fileType: mode_t
        var isDirectory: Bool { fileType == S_IFDIR }
        var isRegularFile: Bool { fileType == S_IFREG }
        let createdSeconds: Int
        let createdNanoseconds: Int

        init(at url: URL) throws {
            var info = stat()
            try url.withUnsafeFileSystemRepresentation { path in
                guard let path else { throw CocoaError(.fileReadInvalidFileName) }
                guard lstat(path, &info) == 0 else {
                    let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                    if code == .ENOENT || code == .ENOTDIR { throw MissingItem(url) }
                    throw POSIXError(code)
                }
            }
            device = info.st_dev
            inode = info.st_ino
            fileType = info.st_mode & S_IFMT
            createdSeconds = info.st_birthtimespec.tv_sec
            createdNanoseconds = info.st_birthtimespec.tv_nsec
        }

        func matches(_ other: Self, on device: dev_t) -> Bool {
            other.device == device && inode == other.inode &&
                createdSeconds == other.createdSeconds && createdNanoseconds == other.createdNanoseconds
        }
    }

    private struct Volume: Sendable {
        private static let keys: Set<URLResourceKey> = [.volumeURLKey, .volumeUUIDStringKey]
        let root: URL
        let uuid: String?

        init?(containing item: URL) {
            guard let values = try? item.resourceValues(forKeys: Self.keys), let root = values.volume else { return nil }
            self.root = root.resolvingSymlinksInPath().standardizedFileURL
            uuid = values.volumeUUIDString
        }

        func mountedDevice(previousDevice: dev_t) throws -> dev_t {
            let freshRoot = URL(fileURLWithPath: root.path, isDirectory: true)
            guard let current = Self(containing: freshRoot), current.root.path == root.path,
                  let identity = try? Identity(at: freshRoot),
                  uuid.map({ $0 == current.uuid }) ?? (identity.device == previousDevice) else {
                let name = root.lastPathComponent.isEmpty ? root.path : root.lastPathComponent
                throw LocalFileOperations.Failure(L10n.text("磁碟「%@」目前無法使用", name))
            }
            return identity.device
        }
    }

    let item: URL
    private let identity: Identity?
    private let volume: Volume?
    private let action: Action

    private init(item: URL, action: Action, previousIdentity: Identity? = nil) {
        self.item = item
        identity = (try? Identity(at: item)) ?? previousIdentity
        volume = Volume(containing: item.deletingLastPathComponent())
        self.action = action
    }

    static func move(_ item: URL, to destination: URL) throws -> Self {
        let identity = try? Identity(at: item)
        try FileManager.default.moveItem(at: item, to: destination)
        return Self(item: destination, action: .move(to: item), previousIdentity: identity)
    }

    static func removeNewItem(_ item: URL, emptyFolderOnly: Bool = false, location: FileTrash = .current) -> Self {
        Self(item: item, action: .trash(emptyFolderOnly: emptyFolderOnly, unlockOwned: true, location: location))
    }

    static func trash(_ item: URL, location: FileTrash = .current) throws -> Self {
        try trash(item, emptyFolderOnly: false, unlockOwned: false, identity: try? Identity(at: item), location: location)
    }

    static func putBack(_ item: URL, to destination: URL, location: FileTrash = .current) throws -> Self {
        let identity = try Identity(at: item)
        _ = try withTemporaryUnlock(at: item, matching: identity, enabled: true) { () -> URL in
            try LocalFileOperations.moveWithoutReplacing(item, to: destination)
            return destination
        }
        return Self(item: destination,
                    action: .trash(emptyFolderOnly: false, unlockOwned: false, location: location),
                    previousIdentity: identity)
    }

    static func setTags(_ tags: [FileTag], on item: URL) throws -> Self {
        let identity = try Identity(at: item)
        let previous = FinderTags.readFileTags(at: item)
        try FinderTags.writeFileTags(tags, to: item)
        return Self(item: item, action: .setTags(previous, replacing: FinderTags.readFileTags(at: item)),
                    previousIdentity: identity)
    }

    private static func trash(_ item: URL, emptyFolderOnly: Bool, unlockOwned: Bool, identity: Identity?, location: FileTrash) throws -> Self {
        let resultingURL = try withTemporaryUnlock(at: item, matching: identity, enabled: unlockOwned) {
            try location.move(item)
        }
        return Self(item: resultingURL,
                    action: .restore(to: item, emptyFolderOnly: emptyFolderOnly, unlockOwned: unlockOwned, location: location),
                    previousIdentity: identity)
    }

    func reverse() throws -> Self {
        guard let identity else { throw MissingItem(item) }
        let current: Identity
        do {
            current = try Identity(at: item)
        } catch let error as MissingItem {
            _ = try volume?.mountedDevice(previousDevice: identity.device)
            throw error
        }
        if current != identity {
            // A remount can assign a new device number to the same volume.
            guard let device = try volume?.mountedDevice(previousDevice: identity.device),
                   identity.matches(current, on: device) else { throw MissingItem(item) }
        }

        switch action {
        case .move(let destination):
            return try Self.move(item, to: destination)
        case .trash(let emptyFolderOnly, let unlockOwned, let location):
            if emptyFolderOnly, try !FileManager.default.contentsOfDirectory(atPath: item.path).isEmpty {
                throw LocalFileOperations.Failure(L10n.text("「%@」已包含項目，無法復原新增資料夾", item.lastPathComponent))
            }
            return try Self.trash(item, emptyFolderOnly: emptyFolderOnly, unlockOwned: unlockOwned,
                                  identity: current, location: location)
        case .restore(let destination, let emptyFolderOnly, let unlockOwned, let location):
            try location.restoring { batch in
                try batch.restore(item, to: destination) { target in
                    _ = try Self.withTemporaryUnlock(at: item, matching: current, enabled: unlockOwned) {
                        try FileManager.default.moveItem(at: item, to: target)
                        return target
                    }
                }
            }
            return Self(item: destination,
                        action: .trash(emptyFolderOnly: emptyFolderOnly, unlockOwned: unlockOwned, location: location),
                        previousIdentity: current)
        case .setTags(let previous, let replaced):
            let tags = FinderTags.readFileTags(at: item)
            let restored = FinderTags.replacing(replaced, with: previous, in: tags)
            if restored != tags { try FinderTags.writeFileTags(restored, to: item) }
            return Self(item: item, action: .setTags(replaced, replacing: previous), previousIdentity: current)
        }
    }

    private static func withTemporaryUnlock(at url: URL, matching expected: Identity?, enabled: Bool,
                                            move: () throws -> URL) throws -> URL {
        guard enabled, let expected else { return try move() }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return try move() }
        let lock = UInt32(UF_IMMUTABLE)
        let kind = info.st_mode & S_IFMT
        guard info.st_flags & lock != 0, info.st_uid == geteuid(),
              kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1) else {
            return try move()
        }
        let fd = open(url.path, O_EVTONLY | O_SYMLINK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var pinned = stat()
        guard fstat(fd, &pinned) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard pinned.st_dev == info.st_dev, pinned.st_ino == expected.inode,
              pinned.st_uid == geteuid(), kind == S_IFDIR || pinned.st_nlink == 1 else {
            throw MissingItem(url)
        }
        if pinned.st_flags & lock != 0, fchflags(fd, pinned.st_flags & ~lock) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            let movedURL = try move()
            var current = stat()
            if fstat(fd, &current) == 0, kind == S_IFDIR || current.st_nlink > 0 {
                _ = fchflags(fd, current.st_flags | lock)
            }
            var movedInfo = stat()
            if lstat(movedURL.path, &movedInfo) == 0, movedInfo.st_ino != pinned.st_ino, movedInfo.st_uid == geteuid() {
                _ = lchflags(movedURL.path, movedInfo.st_flags | lock)
            }
            return movedURL
        } catch {
            var current = stat()
            if fstat(fd, &current) == 0, kind == S_IFDIR || current.st_nlink > 0 {
                _ = fchflags(fd, current.st_flags | lock)
            }
            throw error
        }
    }
}
