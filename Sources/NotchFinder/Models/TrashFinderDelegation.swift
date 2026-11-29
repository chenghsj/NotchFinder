import Darwin
import Foundation

extension TrashRemovalRequest {
    private static let finderEmptyTrashScript = #"""
    try
        with timeout of 300 seconds
            tell application "Finder"
                tell trash
                    set didDisableWarning to false
                    try
                        if warns before emptying then
                            set warns before emptying to false
                            set didDisableWarning to true
                        end if
                    end try
                    try
                        empty
                    on error errMsg number errNum
                        if didDisableWarning then
                            try
                                set warns before emptying to true
                            end try
                        end if
                        error errMsg number errNum
                    end try
                    if didDisableWarning then
                        try
                            set warns before emptying to true
                        end try
                    end if
                end tell
            end tell
        end timeout
        return "0"
    on error errMsg number errNum
        return (errNum as text) & ":" & errMsg
    end try
    """#

    static func parseFinderEmptyTrashOutput(_ output: String) -> FinderEmptyResult {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "0" { return .succeeded }
        if let colon = trimmed.firstIndex(of: ":") {
            let codeString = trimmed[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let message = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let code = Int(codeString) {
                let detail = message.isEmpty ? trimmed : message
                switch code {
                case -128, -60006: return .cancelled
                case -1743: return .automationDenied(detail)
                default: return .failed(detail)
                }
            }
        }
        return .failed(trimmed)
    }

    func canEmptyEntireTrashWithFinder(
        remaining: [Item],
        systemTrashDirectory: URL? = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first,
        externalTrashDirectories: [URL]? = nil
    ) -> Bool {
        let standardizedTrash = directory.standardizedFileURL.path
        guard !remaining.isEmpty,
              systemTrashDirectory?.standardizedFileURL.path == standardizedTrash else {
            return false
        }
        let confirmed = Dictionary(remaining.map { ($0.name, $0.inode) }, uniquingKeysWith: { first, _ in first })
        guard Self.scanDirectoryEntries(at: directory, expectedIdentity: (device, inode), entryAllowed: { name, info in
            if name == ".DS_Store", info.st_mode & S_IFMT == S_IFREG { return true }
            return info.st_dev == device && confirmed[name] == info.st_ino
        }) else {
            return false
        }

        let uid = getuid()
        let externalTrashes: [URL] = externalTrashDirectories ?? {
            let keys: Set<URLResourceKey> = [.volumeIsRootFileSystemKey, .volumeIsReadOnlyKey]
            let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                                options: [.skipHiddenVolumes]) ?? []
            return volumes.compactMap { volume in
                let values = try? volume.resourceValues(forKeys: keys)
                guard values?.volumeIsRootFileSystem != true, values?.volumeIsReadOnly != true else { return nil }
                return volume.appendingPathComponent(".Trashes/\(uid)", isDirectory: true)
            }
        }()

        return externalTrashes
            .filter { $0.standardizedFileURL.path != standardizedTrash }
            .allSatisfy { url in
                Self.scanDirectoryEntries(at: url, missingAllowed: true) { name, info in
                    name == ".DS_Store" && info.st_mode & S_IFMT == S_IFREG
                }
            }
    }

    func waitForRemainingItemsToClear(idleTimeout: TimeInterval = 8, maxTimeout: TimeInterval = 60) throws -> [Item] {
        var remaining = try remainingItems()
        guard !remaining.isEmpty else { return [] }
        let start = Date()
        let maxDeadline = start.addingTimeInterval(maxTimeout)
        var idleDeadline = start.addingTimeInterval(idleTimeout)
        var lastCount = remaining.count
        var lastFingerprint = Self.progressFingerprint(for: remaining, in: directory)

        while !remaining.isEmpty {
            let now = Date()
            if now >= idleDeadline || now >= maxDeadline { break }
            Thread.sleep(forTimeInterval: 0.2)
            remaining = try remainingItems()
            guard !remaining.isEmpty else { break }
            let currentFingerprint = Self.progressFingerprint(for: remaining, in: directory)
            if remaining.count != lastCount || currentFingerprint != lastFingerprint {
                lastCount = remaining.count
                lastFingerprint = currentFingerprint
                idleDeadline = Date().addingTimeInterval(idleTimeout)
            }
        }
        return remaining
    }

    static func runFinderEmptyTrash() throws -> FinderEmptyResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", finderEmptyTrashScript]
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        try process.run()
        let stdoutData = output.fileHandleForReading.readDataToEndOfFile()
        let stderrData = errorOutput.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stdout = String(decoding: stdoutData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stdout.isEmpty {
            return parseFinderEmptyTrashOutput(stdout)
        }
        let stderr = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stderr.isEmpty {
            return parseFinderEmptyTrashOutput(stderr)
        }
        return .failed(POSIXError(.EIO).localizedDescription)
    }

    private static func decodeDirectoryEntryName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        let length = Int(entry.pointee.d_namlen)
        return withUnsafeBytes(of: &entry.pointee.d_name) {
            String(bytes: $0.prefix(length), encoding: .utf8)
        }
    }

    private static func withDirectoryStream<Result>(
        atPath path: String,
        expectedIdentity: (device: dev_t, inode: ino_t)? = nil,
        visit: (_ fd: Int32, _ stream: UnsafeMutablePointer<DIR>) -> Result
    ) -> Result? {
        var root = stat()
        guard lstat(path, &root) == 0, root.st_mode & S_IFMT == S_IFDIR else { return nil }
        if let expectedIdentity, root.st_dev != expectedIdentity.device || root.st_ino != expectedIdentity.inode {
            return nil
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var opened = stat()
        guard fstat(fd, &opened) == 0,
              opened.st_dev == root.st_dev,
              opened.st_ino == root.st_ino,
              let stream = fdopendir(fd) else {
            close(fd)
            return nil
        }
        defer { closedir(stream) }
        return visit(fd, stream)
    }

    private static func scanDirectoryEntries(
        at url: URL,
        expectedIdentity: (device: dev_t, inode: ino_t)? = nil,
        missingAllowed: Bool = false,
        entryAllowed: (String, stat) -> Bool
    ) -> Bool {
        var root = stat()
        if lstat(url.path, &root) != 0 {
            return missingAllowed && errno == ENOENT
        }
        return withDirectoryStream(atPath: url.path, expectedIdentity: expectedIdentity) { fd, stream in
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    return errno == 0
                }
                guard let name = decodeDirectoryEntryName(entry) else { return false }
                if name == "." || name == ".." { continue }
                var info = stat()
                if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                    if errno == ENOENT { continue }
                    return false
                }
                if !entryAllowed(name, info) { return false }
            }
        } ?? false
    }

    private static func directEntryCount(at path: String) -> Int? {
        withDirectoryStream(atPath: path) { _, stream in
            var count = 0
            while let entry = readdir(stream) {
                if let name = decodeDirectoryEntryName(entry), name != ".", name != ".." {
                    count += 1
                }
            }
            return count
        }
    }

    private static func progressFingerprint(for items: [Item], in directory: URL) -> [Int] {
        items.map { item in
            let itemPath = directory.appendingPathComponent(item.name, isDirectory: false).path
            var total = directEntryCount(at: itemPath) ?? 0
            let contentsPath = itemPath + "/Contents"
            if let contentsCount = withDirectoryStream(atPath: contentsPath, visit: { _, stream in
                var count = 0
                var childDirs = 0
                while let entry = readdir(stream) {
                    guard let name = decodeDirectoryEntryName(entry), name != ".", name != ".." else { continue }
                    count += 1
                    if childDirs < 64, let childCount = directEntryCount(at: contentsPath + "/" + name) {
                        count += childCount
                        childDirs += 1
                    }
                }
                return count
            }) {
                total += contentsCount
            }
            return total
        }
    }
}
