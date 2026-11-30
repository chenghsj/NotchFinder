import Darwin
import Foundation

extension TrashRemovalRequest {
    func removeViaExternalStaging(
        remaining: [Item],
        stagingBaseDirectory: URL? = nil,
        runAuthorized: ([String], String) throws -> AuthorizedCommandResult
    ) throws {
        let trashFD = open(directory.path, dirFlags)
        try check(trashFD)
        defer { close(trashFD) }
        var root = stat()
        try check(fstat(trashFD, &root))
        guard root.st_mode & S_IFMT == S_IFDIR, root.st_dev == device, root.st_ino == inode else {
            throw POSIXError(.ESTALE)
        }

        let resolvedTrashPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let candidates: [URL] = if let stagingBaseDirectory {
            [stagingBaseDirectory]
        } else {
            [
                FileManager.default.temporaryDirectory,
                FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ].compactMap { $0 }
        }

        guard let staging = createExternalStagingDirectory(from: candidates, excludingPrefix: resolvedTrashPath) else {
            try checkResult(cancelled: false, denied: true, errors: [])
            return
        }

        let stagingFD = staging.fd
        let stagingURL = staging.url
        let stageInfo = staging.info
        var staged: [Item] = []
        var unmovable: [Item] = []
        var restorations: [PinnedItemRestoration] = []
        var cleanedUp = false

        func restoreAndCleanUp() {
            guard !cleanedUp else { return }
            cleanedUp = true
            if !staged.isEmpty {
                let locked = flock(trashFD, LOCK_EX) == 0
                defer { if locked { flock(trashFD, LOCK_UN) } }
                for item in staged {
                    var current = stat()
                    guard fstatat(stagingFD, item.name, &current, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                    if renameatx_np(stagingFD, item.name, trashFD, item.name, UInt32(RENAME_EXCL)) != 0 {
                        let recovered = "Recovered-" + UUID().uuidString
                        _ = renameatx_np(stagingFD, item.name, trashFD, recovered, UInt32(RENAME_EXCL))
                    }
                }
            }
            for restoration in restorations {
                restoration.restore()
            }
            restorations.removeAll()
            close(stagingFD)
            _ = rmdir(stagingURL.path)
        }
        defer { restoreAndCleanUp() }

        do {
            try check(flock(trashFD, LOCK_EX))
            defer { flock(trashFD, LOCK_UN) }
            for item in remaining {
                var original = stat()
                if fstatat(trashFD, item.name, &original, AT_SYMLINK_NOFOLLOW) != 0 {
                    if errno != ENOENT { unmovable.append(item) }
                    continue
                }
                guard item.matches(original, device: device) else { continue }
                let isApp = (item.name as NSString).pathExtension.lowercased() == "app"
                let restoration: PinnedItemRestoration?
                do {
                    restoration = try PinnedItemRestoration(item.name, in: trashFD, matching: original, unlockApp: isApp)
                } catch let error as POSIXError where error.code == .EACCES || error.code == .EPERM {
                    unmovable.append(item)
                    continue
                }
                if renameatx_np(trashFD, item.name, stagingFD, item.name, UInt32(RENAME_EXCL)) == 0 {
                    if let restoration { restorations.append(restoration) }
                    staged.append(item)
                } else {
                    let code = errno
                    restoration?.restore()
                    if code == ENOENT { continue }
                    unmovable.append(item)
                }
            }
        }

        if staged.isEmpty {
            restoreAndCleanUp()
            try checkResult(cancelled: false, denied: true, errors: [])
            return
        }

        let stagedRequest = Self(directory: stagingURL, device: stageInfo.st_dev, inode: stageInfo.st_ino, items: staged)
        guard try stagedRequest.remainingItems().count == staged.count else { throw POSIXError(.ESTALE) }
        let prompt = L10n.text("Notch Finder 需要管理員授權，才能刪除垃圾桶中剩餘的受保護項目。")
        let result = try runAuthorized(stagedRequest.commands, prompt)
        restoreAndCleanUp()
        try checkResult(cancelled: result.cancelled, denied: result.denied || !unmovable.isEmpty, errors: result.errors)
    }

    private func createExternalStagingDirectory(
        from candidates: [URL],
        excludingPrefix resolvedTrashPath: String
    ) -> (url: URL, fd: Int32, info: stat)? {
        for base in candidates {
            let resolvedBase = base.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedBase != resolvedTrashPath,
                  !resolvedBase.hasPrefix(resolvedTrashPath + "/") else {
                continue
            }
            var baseInfo = stat()
            guard lstat(resolvedBase, &baseInfo) == 0,
                  baseInfo.st_mode & S_IFMT == S_IFDIR,
                  baseInfo.st_dev == device else {
                continue
            }
            let stagingURL = URL(fileURLWithPath: resolvedBase, isDirectory: true)
                .appendingPathComponent(".notchfinder-auth-trash-\(UUID().uuidString)", isDirectory: true)
            guard mkdir(stagingURL.path, 0o700) == 0 else { continue }
            let fd = open(stagingURL.path, dirFlags)
            guard fd >= 0 else {
                _ = rmdir(stagingURL.path)
                continue
            }
            var info = stat()
            guard fstat(fd, &info) == 0,
                  info.st_dev == device,
                  info.st_uid == geteuid(),
                  info.st_mode & 0o777 == 0o700 else {
                close(fd)
                _ = rmdir(stagingURL.path)
                continue
            }
            return (stagingURL, fd, info)
        }
        return nil
    }
}

private final class PinnedItemRestoration {
    private let fd: Int32
    private var originalMode: mode_t?
    private var restoreLock = false
    private var closed = false

    init?(_ name: String, in parent: Int32, matching info: stat, unlockApp: Bool) throws {
        let kind = info.st_mode & S_IFMT
        let lock = UInt32(UF_IMMUTABLE)
        let owned = info.st_uid == geteuid()
        let needsUnlock = unlockApp && owned && (info.st_flags & lock != 0)
            && (kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1))
        let needsWritableDirectory = kind == S_IFDIR && owned && (info.st_mode & 0o300 != 0o300)
        guard needsUnlock || needsWritableDirectory else { return nil }
        guard info.st_flags & UInt32(SF_IMMUTABLE | SF_APPEND | UF_APPEND) == 0 else {
            throw POSIXError(.EPERM)
        }
        if !unlockApp, info.st_flags & lock != 0 {
            throw POSIXError(.EPERM)
        }

        let flags = (kind == S_IFDIR ? O_SEARCH : O_EVTONLY) | O_NOFOLLOW | O_CLOEXEC
        let descriptor = openat(parent, name, flags)
        try check(descriptor)
        do {
            var pinned = stat()
            try check(fstat(descriptor, &pinned))
            guard pinned.st_dev == info.st_dev,
                  pinned.st_ino == info.st_ino,
                  pinned.st_uid == geteuid(),
                  kind == S_IFDIR || pinned.st_nlink == 1 else {
                throw POSIXError(.ESTALE)
            }
            fd = descriptor
            if needsUnlock, pinned.st_flags & lock != 0 {
                try check(fchflags(fd, pinned.st_flags & ~lock))
                restoreLock = true
            }
            if needsWritableDirectory, pinned.st_mode & 0o300 != 0o300 {
                let mode = pinned.st_mode & 0o7777
                do {
                    try check(fchmod(fd, mode | 0o300))
                    originalMode = mode
                } catch {
                    if restoreLock {
                        fchflags(fd, pinned.st_flags | lock)
                    }
                    throw error
                }
            }
        } catch {
            close(descriptor)
            throw error
        }
    }

    func restore() {
        guard !closed else { return }
        closed = true
        defer { close(fd) }
        var pinned = stat()
        guard fstat(fd, &pinned) == 0, pinned.st_nlink > 0 else { return }
        if let originalMode {
            fchmod(fd, originalMode)
        }
        if restoreLock {
            var current = stat()
            let flags = fstat(fd, &current) == 0 ? current.st_flags : pinned.st_flags
            fchflags(fd, flags | UInt32(UF_IMMUTABLE))
        }
    }
}

private let dirFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
private var currentError: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
private func check(_ result: Int32) throws {
    if result == -1 { throw currentError }
}
