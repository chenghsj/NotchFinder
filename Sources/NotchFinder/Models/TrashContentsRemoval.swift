import Darwin
import Foundation

enum TrashEmptyingProgress: Equatable, Sendable {
    case preparing
    case removing(name: String, fraction: Double)
    case authorizing
}

// Perform ordinary removal in the app process so macOS checks Notch Finder's App Management access.
// Keep the original directory open across the claim, deletion and any necessary restoration.
extension TrashRemovalRequest {
    func remove(from root: Int32, progress: (TrashEmptyingProgress) -> Void) throws -> [RemovalFailure] {
        guard !items.isEmpty else { return [] }
        try check(flock(root, LOCK_EX))
        defer { flock(root, LOCK_UN) }
        let stagingName = ".notchfinder-trash-" + UUID().uuidString
        if mkdirat(root, stagingName, 0o700) != 0 {
            let error = currentError
            if error.code == .EACCES || error.code == .EPERM {
                return items.map { RemovalFailure(name: $0.name, code: Int(error.code.rawValue), message: error.localizedDescription) }
            }
            throw error
        }
        let staging = try openDirectory(stagingName, in: root)
        defer { close(staging) }
        var stage = stat()
        try check(fstat(staging, &stage))
        guard stage.st_uid == geteuid(), stage.st_mode & 0o777 == 0o700 else { throw POSIXError(.EPERM) }
        // Count entries, including package contents, without following links or crossing volumes.
        // The total is a snapshot. Other processes may still restore or add files during cleanup.
        var total = 0
        let counter = TrashTree(root: root, device: device, mode: .count)
        for item in items {
            try? counter.visit(item.name, expected: item.inode) { total += 1 }
        }
        let preflight = TrashTree(root: staging, device: device, mode: .preflight)
        let remover = TrashTree(root: staging, device: device, mode: .remove)
        var removed = 0
        var failures: [RemovalFailure] = []
        for item in items {
            func report() {
                progress(.removing(name: item.name, fraction: min(1, Double(removed) / Double(max(1, total)))))
            }
            report()
            let claim = UUID().uuidString
            let isApp = (item.name as NSString).pathExtension.lowercased() == "app"
            var appLock: Int32?
            defer { restoreUserLock(appLock) }
            do {
                let original = try attributes(item.name, in: root)
                guard original.st_dev == device, original.st_ino == item.inode else { continue }
                if isApp && original.st_mode & S_IFMT == S_IFDIR {
                    appLock = try clearUserLock(item.name, in: root, matching: original)
                }
                try check(renameatx_np(root, item.name, staging, claim, UInt32(RENAME_EXCL)))
            } catch let error as POSIXError {
                if error.code != .ENOENT {
                    failures.append(.init(name: item.name, code: Int(error.code.rawValue), message: error.localizedDescription))
                }
                continue
            }
            do {
                let claimed = try attributes(claim, in: staging)
                if claimed.st_dev == device, claimed.st_ino == item.inode {
                    if claimed.st_mode & S_IFMT == S_IFDIR {
                        try preflight.visit(claim, expected: item.inode, inApp: isApp) {}
                    }
                    try remover.visit(claim, expected: item.inode, inApp: isApp) {
                        removed += 1
                        report()
                    }
                    continue
                }
            } catch let error as POSIXError {
                failures.append(.init(name: item.name, code: Int(error.code.rawValue), message: error.localizedDescription))
            }
            if renameatx_np(staging, claim, root, item.name, UInt32(RENAME_EXCL)) != 0 {
                let recovered = "Recovered-" + claim
                guard renameatx_np(staging, claim, root, recovered, UInt32(RENAME_EXCL)) == 0 else {
                    let error = currentError
                    let retained = directory.appending(path: stagingName).appending(path: claim)
                    throw LocalFileOperations.Failure("\(retained.path): \(error.localizedDescription)")
                }
                failures.append(.init(name: item.name, code: 0, message: directory.appending(path: recovered).path))
            }
        }
        var current = stat()
        if fstatat(root, stagingName, &current, AT_SYMLINK_NOFOLLOW) == 0,
           current.st_dev == stage.st_dev, current.st_ino == stage.st_ino {
            try check(unlinkat(root, stagingName, AT_REMOVEDIR))
        }
        return failures
    }
}

private let dirFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
private var currentError: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
private func check(_ result: Int32) throws {
    if result == -1 { throw currentError }
}

private func openDirectory(_ name: String, in parent: Int32) throws -> Int32 {
    let fd = openat(parent, name, dirFlags)
    try check(fd)
    return fd
}

private func attributes(_ name: String, in parent: Int32) throws -> stat {
    var info = stat()
    try check(fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW))
    return info
}

private struct ChildEntry {
    let name: String
    let isKnownNonDirectory: Bool
}

private func childEntries(in directory: Int32) throws -> [ChildEntry] {
    let reader = try openDirectory(".", in: directory)
    guard let stream = fdopendir(reader) else {
        let error = currentError
        close(reader)
        throw error
    }
    defer { closedir(stream) }
    var entries: [ChildEntry] = []
    while true {
        errno = 0
        guard let entry = readdir(stream) else {
            if errno != 0 { throw currentError }
            return entries
        }
        let length = Int(entry.pointee.d_namlen)
        let fileType = entry.pointee.d_type
        let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
        guard let name else { throw POSIXError(.EILSEQ) }
        if name != ".", name != ".." {
            let isKnownNonDirectory = fileType != UInt8(DT_UNKNOWN) && fileType != UInt8(DT_DIR)
            entries.append(ChildEntry(name: name, isKnownNonDirectory: isKnownNonDirectory))
        }
    }
}

// Keep a descriptor until the entry is unlinked or restored. A hard-linked file's
// flags also apply to names outside the package, so leave its lock in place.
private func clearUserLock(_ name: String, in parent: Int32, matching info: stat) throws -> Int32? {
    let lock = UInt32(UF_IMMUTABLE)
    let kind = info.st_mode & S_IFMT
    guard info.st_flags & lock != 0, info.st_uid == geteuid(),
          kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1) else { return nil }
    let fd = openat(parent, name, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
    try check(fd)
    do {
        var pinned = stat()
        try check(fstat(fd, &pinned))
        guard pinned.st_dev == info.st_dev, pinned.st_ino == info.st_ino,
              pinned.st_uid == geteuid(), kind == S_IFDIR || pinned.st_nlink == 1 else { throw POSIXError(.ESTALE) }
        guard pinned.st_flags & lock != 0 else { close(fd); return nil }
        try check(fchflags(fd, pinned.st_flags & ~lock))
        return fd
    } catch {
        close(fd)
        throw error
    }
}

private func restoreUserLock(_ fd: Int32?) {
    guard let fd else { return }
    defer { close(fd) }
    var pinned = stat()
    if fstat(fd, &pinned) == 0, pinned.st_nlink > 0 {
        fchflags(fd, pinned.st_flags | UInt32(UF_IMMUTABLE))
    }
}

// Cache the current directory only. Ancestors are identified by name and inode and
// can be reopened from the pinned root without following links or crossing devices.
private final class TrashTree {
    enum Mode {
        case count, preflight, remove
    }

    private final class Directory {
        let name: String
        let inode: ino_t
        let uid: uid_t
        let mode: mode_t
        let parent: Directory?
        let inApp: Bool

        init(_ name: String, info: stat, parent: Directory?, inApp: Bool) {
            self.name = name
            inode = info.st_ino
            uid = info.st_uid
            mode = info.st_mode
            self.parent = parent
            self.inApp = inApp
        }
    }

    private final class Handle {
        let fd: Int32
        private var originalMode: mode_t?
        private var restoreLock = false

        init(_ fd: Int32) { self.fd = fd }

        func prepareForInspection(_ info: stat) throws {
            guard info.st_uid == geteuid(), info.st_mode & 0o100 == 0 else { return }
            if info.st_flags & UInt32(UF_IMMUTABLE) != 0 {
                try check(fchflags(fd, info.st_flags & ~UInt32(UF_IMMUTABLE)))
                restoreLock = true
            }
            try check(fchmod(fd, (info.st_mode & 0o7777) | 0o100))
            originalMode = info.st_mode & 0o7777
        }

        func prepareForRemoval(_ info: stat) throws {
            guard info.st_uid == geteuid() else { return }
            if info.st_flags & UInt32(UF_IMMUTABLE) != 0 {
                try check(fchflags(fd, info.st_flags & ~UInt32(UF_IMMUTABLE)))
                restoreLock = true
            }
            if info.st_mode & 0o300 != 0o300 {
                try check(fchmod(fd, (info.st_mode & 0o7777) | 0o300))
                originalMode = info.st_mode & 0o7777
            }
        }

        deinit {
            if let originalMode { fchmod(fd, originalMode) }
            if restoreLock { restoreUserLock(fd) } else { close(fd) }
        }
    }

    private let root: Int32
    private let device: dev_t
    private let mode: Mode
    private var cached: (directory: Directory, handle: Handle)?

    init(root: Int32, device: dev_t, mode: Mode) {
        self.root = root
        self.device = device
        self.mode = mode
    }

    private enum Step {
        case inspect(String, parent: Directory?, expected: ino_t?, knownNonDirectory: Bool = false)
        case unlinkDirectory(Directory)
    }

    func visit(_ name: String, expected: ino_t, inApp: Bool = false, didVisit: () -> Void) throws {
        defer { cached = nil }
        var pending = [Step.inspect(name, parent: nil, expected: expected)]
        while let step = pending.popLast() {
            do {
                switch step {
                case .inspect(let name, let parent, let expected, let knownNonDirectory):
                    let parentFD = try descriptor(for: parent)
                    let insideApp = parent?.inApp ?? inApp
                    if parent != nil, expected == nil, knownNonDirectory,
                       mode == .count || (mode == .remove && !insideApp) {
                        if mode == .remove {
                            try check(unlinkat(parentFD, name, 0))
                        }
                        didVisit()
                        continue
                    }
                    let info = try attributes(name, in: parentFD)
                    guard info.st_dev == device else { throw POSIXError(.EBUSY) }
                    guard expected == nil || expected == info.st_ino else { throw POSIXError(.ESTALE) }
                    if mode == .preflight {
                        try verifyRemovable(info, name: name, parent: parent, insideApp: insideApp)
                    }
                    if mode == .count { didVisit() }
                    if info.st_mode & S_IFMT == S_IFDIR {
                        let app = insideApp || (parent != nil && (name as NSString).pathExtension.lowercased() == "app")
                        let directory = Directory(name, info: info, parent: parent, inApp: app)
                        let dirHandle = try handle(for: directory)
                        let children = try childEntries(in: dirHandle.fd)
                        if mode == .preflight, !children.isEmpty {
                            try verifyWritableDirectory(info, fd: dirHandle.fd, inApp: app)
                        }
                        if mode == .remove { pending.append(.unlinkDirectory(directory)) }
                        for child in children.reversed() {
                            pending.append(.inspect(child.name, parent: directory, expected: nil,
                                                    knownNonDirectory: child.isKnownNonDirectory))
                        }
                    } else if mode == .remove {
                        let lock = insideApp ? try clearUserLock(name, in: parentFD, matching: info) : nil
                        defer { restoreUserLock(lock) }
                        try check(unlinkat(parentFD, name, 0))
                        didVisit()
                    }
                case .unlinkDirectory(let directory):
                    // Keep both inodes pinned (and writable, if necessary) through unlink.
                    let child = try handle(for: directory)
                    try withExtendedLifetime(child) {
                        let parentFD = try descriptor(for: directory.parent)
                        let current = try attributes(directory.name, in: parentFD)
                        guard current.st_dev == device, current.st_ino == directory.inode else { throw POSIXError(.ESTALE) }
                        try check(unlinkat(parentFD, directory.name, AT_REMOVEDIR))
                    }
                    didVisit()
                }
            } catch {
                // The progress estimate may skip unreadable branches. Preflight and deletion must report errors.
                if mode != .count { throw error }
            }
        }
    }

    private func verifyRemovable(_ info: stat, name: String, parent: Directory?, insideApp: Bool) throws {
        let unremovableFlags = UInt32(SF_IMMUTABLE | SF_APPEND | UF_APPEND)
        guard info.st_flags & unremovableFlags == 0 else { throw POSIXError(.EPERM) }
        if let parent, parent.mode & S_ISTXT != 0, parent.uid != geteuid(), info.st_uid != geteuid() {
            throw POSIXError(.EACCES)
        }
        guard info.st_flags & UInt32(UF_IMMUTABLE) != 0 else { return }
        let kind = info.st_mode & S_IFMT
        let appEntry = insideApp || (parent != nil && kind == S_IFDIR && (name as NSString).pathExtension.lowercased() == "app")
        guard appEntry, info.st_uid == geteuid(),
              kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1) else {
            throw POSIXError(.EPERM)
        }
    }

    private func verifyWritableDirectory(_ info: stat, fd: Int32, inApp: Bool) throws {
        if inApp, info.st_uid == geteuid() { return }
        guard info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) == 0 else {
            throw POSIXError(.EPERM)
        }
        try check(faccessat(fd, ".", W_OK | X_OK, AT_EACCESS))
    }

    private func handle(for directory: Directory) throws -> Handle {
        if let cached, cached.directory === directory { return cached.handle }
        func select(_ directory: Directory, named name: String, in parent: Int32) throws -> Handle {
            let handle = Handle(try openDirectory(name, in: parent))
            var info = stat()
            try check(fstat(handle.fd, &info))
            guard info.st_dev == device, info.st_ino == directory.inode else { throw POSIXError(.ESTALE) }
            if directory.inApp {
                if mode == .remove { try handle.prepareForRemoval(info) }
                else if mode == .preflight { try handle.prepareForInspection(info) }
            }
            cached = (directory, handle)
            return handle
        }
        if let cached, cached.directory.parent === directory,
           let parent = try? select(directory, named: "..", in: cached.handle.fd) {
            return parent
        }
        var parentFD = root
        var missing: [Directory] = []
        var ancestor = directory.parent
        while let next = ancestor {
            if let cached, next === cached.directory {
                parentFD = cached.handle.fd
                break
            }
            missing.append(next)
            ancestor = next.parent
        }
        for next in missing.reversed() {
            parentFD = try select(next, named: next.name, in: parentFD).fd
        }
        return try select(directory, named: directory.name, in: parentFD)
    }

    private func descriptor(for directory: Directory?) throws -> Int32 {
        guard let directory else { return root }
        return try handle(for: directory).fd
    }
}
