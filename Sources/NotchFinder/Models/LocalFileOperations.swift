import Darwin
import Foundation

enum LocalFileOperations {
    struct Failure: LocalizedError {
        let errorDescription: String?
        let reversals: [FileReversal]
        let trashRecovery: TrashRemovalRequest?

        init(_ message: String, reversals: [FileReversal] = [], trashRecovery: TrashRemovalRequest? = nil) {
            errorDescription = message
            self.reversals = reversals
            self.trashRecovery = trashRecovery
        }
    }

    static func checkedName(_ name: String) throws -> String {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name != ".", name != "..", !name.contains("/"), !name.contains(":"), !name.contains("\0") else {
            throw Failure(L10n.text("請輸入有效的名稱"))
        }
        return name
    }

    static func createFolder(named name: String, in folder: URL) throws -> [FileReversal] {
        let destination = folder.appendingPathComponent(try checkedName(name), isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        return [.removeNewItem(destination, emptyFolderOnly: true)]
    }

    static func rename(_ item: URL, to name: String) throws -> [FileReversal] {
        let name = try checkedName(name)
        guard name != item.lastPathComponent else { return [] }
        let directory = item.deletingLastPathComponent()
        let destination = directory.appendingPathComponent(name, isDirectory: item.hasDirectoryPath)
        return [try .move(item, to: destination)]
    }

    static func copy(_ items: [URL], into folder: URL) throws -> [FileReversal] {
        let resolvedFolder = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return try perform(items, verb: L10n.text("複製")) { source in
            let resolvedSource = source.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedFolder != resolvedSource,
                  !resolvedFolder.hasPrefix(resolvedSource == "/" ? "/" : resolvedSource + "/") else {
                throw Failure(L10n.text("無法將資料夾複製到自己裡面"))
            }
            return try copyItem(source, into: folder)
        }
    }

    @discardableResult
    static func drop(_ items: [URL], into folder: URL, copies: Bool) throws -> [FileReversal] {
        let folder = folder.resolvingSymlinksInPath().standardizedFileURL
        let folderValues = try folder.resourceValues(forKeys: [.fileResourceIdentifierKey, .volumeURLKey])
        var ancestorIdentifiers: [any NSObjectProtocol] = []
        var ancestor = folder
        while true {
            if let identifier = try ancestor.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier {
                ancestorIdentifiers.append(identifier)
            }
            if ancestor.path == "/" { break }
            ancestor.deleteLastPathComponent()
        }

        return try perform(topLevelSources(items), verb: L10n.text("放入資料夾")) { source in
            let parent = source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            let parentValues = try parent.resourceValues(forKeys: [.fileResourceIdentifierKey, .volumeURLKey])
            let sameParent = parent.path == folder.path ||
                folderValues.fileResourceIdentifier?.isEqual(parentValues.fileResourceIdentifier) == true
            let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileResourceIdentifierKey])
            if values.isDirectory == true && values.isSymbolicLink != true {
                let resolvedSource = source.resolvingSymlinksInPath().standardizedFileURL.path
                let isAncestor = ancestorIdentifiers.contains { $0.isEqual(values.fileResourceIdentifier) }
                guard !isAncestor, folder.path != resolvedSource,
                      !folder.path.hasPrefix(resolvedSource == "/" ? "/" : resolvedSource + "/") else {
                    throw Failure(L10n.text("無法將資料夾放入自己或其子資料夾"))
                }
            }

            if sameParent {
                return copies ? try copyItem(source, into: folder, duplicate: true) : nil
            }
            if !copies, let volume = folderValues.volume, volume == parentValues.volume {
                let destination = folder.appendingPathComponent(source.lastPathComponent, isDirectory: source.hasDirectoryPath)
                return try .move(source, to: destination)
            }
            return try copyItem(source, into: folder)
        }
    }

    private static func copyItem(_ source: URL, into folder: URL, duplicate: Bool = false,
                                 trashLocation: FileTrash = .current) throws -> FileReversal {
        let manager = FileManager.default
        let name = source.lastPathComponent
        let destination = folder.appendingPathComponent(name, isDirectory: source.hasDirectoryPath)
        if !duplicate, manager.fileExists(atPath: destination.path) {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
        }

        // An interrupted recursive copy can leave a partial tree. Publish only the completed item.
        let staging = folder.appendingPathComponent(".notchfinder-copy-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let draft = staging.appendingPathComponent("item", isDirectory: source.hasDirectoryPath)
        let copy = Result {
            try manager.copyItem(at: source, to: draft)
            return try publishCopy(draft, to: destination, duplicate: duplicate, trashLocation: trashLocation)
        }
        do {
            try removeCopyStaging(staging)
        } catch {
            let cleanupError = "\(staging.path): \(error.localizedDescription)"
            switch copy {
            case .success(let change):
                throw Failure(cleanupError, reversals: [change])
            case .failure(let failure):
                throw Failure(failure.localizedDescription + "\n" + cleanupError, reversals: (failure as? Failure)?.reversals ?? [])
            }
        }
        return try copy.get()
    }

    static func publishCopy(_ draft: URL, to destination: URL, duplicate: Bool = false,
                            trashLocation: FileTrash = .current) throws -> FileReversal {
        // Keep the descriptor across the rename so the lock is restored on the copied inode.
        let descriptor = open(draft.path, O_EVTONLY | O_SYMLINK | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        let unlocked = info.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)
        if unlocked != info.st_flags, fchflags(descriptor, unlocked) != 0 {
            throw posixError()
        }
        var number = 2
        while true {
            let target = duplicate
                ? destination.deletingLastPathComponent().appendingPathComponent(
                    duplicateName(for: destination.lastPathComponent, number: number), isDirectory: destination.hasDirectoryPath)
                : destination
            do {
                try moveWithoutReplacing(draft, to: target)
                let reversal = FileReversal.removeNewItem(target, location: trashLocation)
                if unlocked != info.st_flags, fchflags(descriptor, info.st_flags) != 0 {
                    throw Failure(posixError().localizedDescription, reversals: [reversal])
                }
                return reversal
            } catch let error as CocoaError where duplicate && error.code == .fileWriteFileExists {
                number += 1
            }
        }
    }

    static func removeCopyStaging(_ staging: URL) throws {
        let manager = FileManager.default
        do { try manager.removeItem(at: staging) }
        catch {
            // A partial copy can include read-only directories and locked descendants.
            func unlock(_ path: String) throws {
                var info = stat()
                guard lstat(path, &info) == 0 else { throw posixError() }
                let flags = info.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)
                if flags != info.st_flags, lchflags(path, flags) != 0 {
                    throw posixError()
                }
                guard info.st_mode & S_IFMT == S_IFDIR else { return }
                if info.st_mode & 0o700 != 0o700, chmod(path, info.st_mode | 0o700) != 0 {
                    throw posixError()
                }
                for name in try manager.contentsOfDirectory(atPath: path) { try unlock(path + "/" + name) }
            }
            try unlock(staging.path)
            try manager.removeItem(at: staging)
        }
    }

    static func duplicateName(for name: String, number: Int) -> String {
        var stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var suffix = ext.isEmpty ? " \(number)" : " \(number).\(ext)"
        if suffix.utf8.count >= Int(NAME_MAX) {
            stem = name
            suffix = " \(number)"
        }
        while stem.utf8.count + suffix.utf8.count > Int(NAME_MAX) { stem.removeLast() }
        return stem + suffix
    }

    static func moveWithoutReplacing(_ source: URL, to destination: URL) throws {
        let code = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
        }
        switch code {
        case 0: return
        case EEXIST: throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
        case ENOTSUP: try FileManager.default.moveItem(at: source, to: destination)
        default: throw posixError(code)
        }
    }

    static func duplicate(_ items: [URL], trashLocation: FileTrash = .current) throws -> [FileReversal] {
        try perform(topLevelSources(items), verb: L10n.text("製作副本")) { source in
            guard source.path != "/" else {
                throw Failure(L10n.text("無法複製此項目"))
            }
            let folder = source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            return try copyItem(source, into: folder, duplicate: true, trashLocation: trashLocation)
        }
    }

    static func tags(for items: [URL], fallbackColors: [String: FinderTagColor] = [:]) -> (common: Set<String>, any: Set<String>, ordered: [FileTag]) {
        var common: Set<String>?
        var any: Set<String> = []
        var ordered: [FileTag] = []
        for item in items {
            let itemTags = FinderTags.readFileTags(at: item, fallbackColors: fallbackColors)
            for tag in itemTags where any.insert(tag.name).inserted {
                ordered.append(tag)
            }
            let itemSet = Set(itemTags.map(\.name))
            common = common.map { $0.intersection(itemSet) } ?? itemSet
        }
        return (common ?? [], any, ordered)
    }

    private static func tagTargets(_ items: [URL]) -> [URL] {
        items.filter { $0.isFileURL && $0.path.hasPrefix("/") }
    }

    static func addTag(_ tag: FileTag, to items: [URL], fallbackColors: [String: FinderTagColor] = [:]) throws -> [FileReversal] {
        let targets = tagTargets(items)
        guard !targets.isEmpty else { return [] }
        return try perform(targets, verb: L10n.text("設定標籤")) { item in
            var current = FinderTags.readFileTags(at: item, fallbackColors: fallbackColors)
            if let existingIndex = current.firstIndex(where: { $0.name == tag.name }) {
                guard current[existingIndex].color != tag.color else { return nil }
                current[existingIndex].color = tag.color
            } else {
                current.append(tag)
            }
            return try .setTags(current, on: item)
        }
    }

    static func toggleTag(_ tag: FileTag, on items: [URL], fallbackColors: [String: FinderTagColor] = [:]) throws -> [FileReversal] {
        let targets = tagTargets(items)
        guard !targets.isEmpty else { return [] }
        let removesTag = targets.allSatisfy { url in
            FinderTags.readFileTags(at: url, fallbackColors: fallbackColors).contains { $0.name == tag.name }
        }
        return try perform(targets, verb: L10n.text("設定標籤")) { item in
            var current = FinderTags.readFileTags(at: item, fallbackColors: fallbackColors)
            if removesTag {
                guard current.contains(where: { $0.name == tag.name }) else { return nil }
                current.removeAll { $0.name == tag.name }
            } else if let existingIndex = current.firstIndex(where: { $0.name == tag.name }) {
                guard current[existingIndex].color != tag.color else { return nil }
                current[existingIndex].color = tag.color
            } else {
                current.append(tag)
            }
            return try .setTags(current, on: item)
        }
    }

    static func toggleTag(_ tag: String, on items: [URL]) throws -> [FileReversal] {
        try toggleTag(FileTag(name: tag, color: .inferred(from: tag)), on: items)
    }

    static func removeTag(named name: String, from items: [URL], fallbackColors: [String: FinderTagColor] = [:]) throws -> [FileReversal] {
        return try perform(tagTargets(items), verb: L10n.text("移除標籤")) { item in
            var current = FinderTags.readFileTags(at: item, fallbackColors: fallbackColors)
            guard current.contains(where: { $0.name == name }) else { return nil }
            current.removeAll { $0.name == name }
            return try .setTags(current, on: item)
        }
    }

    static func replaceTag(named oldName: String, with updated: FileTag, on items: [URL],
                           fallbackColors: [String: FinderTagColor] = [:]) throws -> [FileReversal] {
        return try perform(tagTargets(items), verb: L10n.text("設定標籤")) { item in
            var current = FinderTags.readFileTags(at: item, fallbackColors: fallbackColors)
            guard let index = current.firstIndex(where: { $0.name == oldName }) else { return nil }
            guard current[index] != updated else { return nil }
            current[index] = updated
            var seen: Set<String> = []
            current = current.filter { seen.insert($0.name).inserted }
            return try .setTags(current, on: item)
        }
    }

    static func clearTags(on items: [URL]) throws -> [FileReversal] {
        return try perform(tagTargets(items), verb: L10n.text("清除標籤")) { item in
            let current = FinderTags.readFileTags(at: item)
            guard !current.isEmpty else { return nil }
            return try .setTags([], on: item)
        }
    }

    static func putBack(_ items: [URL], from trashDirectory: URL, location: FileTrash = .current) throws -> [FileReversal] {
        let standardizedTrash = trashDirectory.standardizedFileURL.path
        return try perform(topLevelSources(items), verb: L10n.text("放回原處")) { source in
            guard source.deletingLastPathComponent().standardizedFileURL.path == standardizedTrash else {
                throw Failure(L10n.text("找不到「%@」原本的位置", source.lastPathComponent))
            }
            guard let destination = location.originalURL(for: source) else {
                throw Failure(L10n.text("找不到「%@」原本的位置", source.lastPathComponent))
            }
            let parent = destination.deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw Failure(L10n.text("原來的資料夾「%@」已不存在", parent.lastPathComponent))
            }
            return try .putBack(source, to: destination, location: location)
        }
    }

    static func deleteImmediately(_ items: [URL], progress: (TrashEmptyingProgress) -> Void = { _ in }) throws {
        let sources = topLevelSources(items).filter { $0.path != "/" }
        guard !sources.isEmpty else { return }
        var byParent: [URL: [String]] = [:]
        var parentOrder: [URL] = []
        for source in sources {
            let parent = source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            if byParent[parent] == nil { parentOrder.append(parent) }
            byParent[parent, default: []].append(source.lastPathComponent)
        }
        var failures: [String] = []
        for parent in parentOrder {
            let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else {
                let error = posixError()
                for name in byParent[parent, default: []] {
                    failures.append("\(name)（\(error.localizedDescription)）")
                }
                continue
            }
            defer { close(descriptor) }
            var root = stat()
            guard fstat(descriptor, &root) == 0 else {
                failures.append("\(parent.lastPathComponent)（\(posixError().localizedDescription)）")
                continue
            }
            var snapshot: [TrashRemovalRequest.Item] = []
            for name in byParent[parent, default: []] {
                var info = stat()
                if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                    let code = errno
                    if code != ENOENT {
                        failures.append("\(name)（\(posixError(code).localizedDescription)）")
                    }
                } else if info.st_dev != root.st_dev {
                    failures.append("\(name)（\(POSIXError(.EBUSY).localizedDescription)）")
                } else {
                    snapshot.append(.init(name: name, inode: info.st_ino))
                }
            }
            guard !snapshot.isEmpty else { continue }
            let request = TrashRemovalRequest(directory: parent, device: root.st_dev, inode: root.st_ino, items: snapshot)
            do {
                for failure in try request.remove(from: descriptor, progress: progress) {
                    failures.append("\(failure.name)（\(failure.message)）")
                }
            } catch {
                failures.append("\(parent.lastPathComponent)（\(error.localizedDescription)）")
            }
        }
        if !failures.isEmpty {
            throw Failure(failures.joined(separator: "\n"))
        }
    }

    static func compress(_ items: [URL]) throws -> [FileReversal] {
        let sources = topLevelSources(items)
        guard let first = sources.first else { return [] }
        let folder = first.deletingLastPathComponent()
        let resolvedFolder = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard sources.allSatisfy({ source in
            source.path != "/" &&
                source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == resolvedFolder
        }) else {
            throw Failure(L10n.text("請選擇同一個資料夾內的項目來壓縮"))
        }

        let archive = try ZipArchive.create(in: folder, names: sources.map(\.lastPathComponent))
        return [.removeNewItem(archive)]
    }

    static func trash(_ items: [URL]) throws -> [FileReversal] {
        try perform(topLevelSources(items), verb: L10n.text("移到垃圾桶")) { try .trash($0) }
    }

    static func emptyTrash(at directory: URL, only selectedNames: Set<String>? = nil,
                           retrying request: TrashRemovalRequest? = nil,
                           authorize: (TrashRemovalRequest) throws -> Void = { try $0.removeWithAdministratorPrivileges() },
                           progress: (TrashEmptyingProgress) -> Void = { _ in }) throws {
        // Keep deletion rooted in the opened Trash even if its path changes during the operation.
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        defer { close(descriptor) }

        var root = stat()
        guard fstat(descriptor, &root) == 0 else { throw POSIXError(.EIO) }
        let items: [(name: String, expectedInode: ino_t?)]
        if let request {
            guard directory.standardizedFileURL == request.directory.standardizedFileURL,
                  root.st_dev == request.device, root.st_ino == request.inode else { throw POSIXError(.ESTALE) }
            items = try request.remainingItems().map { ($0.name, $0.inode) }
        } else {
            items = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .map(\.lastPathComponent)
                .filter { selectedNames == nil || selectedNames?.contains($0) == true }
                .map { ($0, nil) }
        }
        var snapshot: [TrashRemovalRequest.Item] = []
        var failures: [String] = []
        for (name, expectedInode) in items {
            var info = stat()
            let code: Int32
            if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                code = errno
            } else if info.st_dev != root.st_dev {
                code = EBUSY
            } else {
                if expectedInode == nil || expectedInode == info.st_ino {
                    snapshot.append(.init(name: name, inode: info.st_ino))
                }
                continue
            }
            if code != ENOENT {
                failures.append("\(name)（\(posixError(code).localizedDescription)）")
            }
        }
        let removal = TrashRemovalRequest(directory: directory, device: root.st_dev, inode: root.st_ino, items: snapshot)
        var deniedNames: Set<String> = []
        for failure in try removal.remove(from: descriptor, progress: progress) {
            if failure.code == EACCES || failure.code == EPERM { deniedNames.insert(failure.name) }
            else { failures.append("\(failure.name)（\(failure.message)）") }
        }
        let denied = snapshot.filter { deniedNames.contains($0.name) }

        if !denied.isEmpty {
            progress(.authorizing)
            let request = TrashRemovalRequest(directory: directory, device: root.st_dev, inode: root.st_ino, items: denied)
            do { try authorize(request) }
            catch let error as Failure {
                failures.append(error.localizedDescription)
                throw Failure(failures.joined(separator: "\n"), trashRecovery: error.trashRecovery)
            } catch { failures.append(error.localizedDescription) }
        }
        if !failures.isEmpty { throw Failure(failures.joined(separator: "\n")) }
    }

    private static func topLevelSources(_ items: [URL]) -> [URL] {
        var seen: Set<String> = []
        var folders: Set<String> = []
        var sources: [(url: URL, parent: URL)] = []
        for source in items where source.isFileURL && source.path.hasPrefix("/") {
            // Resolve parent aliases without following a selected symbolic link itself.
            let parent = source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            let path = parent.appendingPathComponent(source.lastPathComponent).path
            guard seen.insert(path).inserted else { continue }
            sources.append((source, parent))
            let values = try? source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isDirectory == true, values?.isSymbolicLink != true { folders.insert(path) }
        }
        guard !folders.isEmpty else { return sources.map(\.url) }
        return sources.compactMap { source, parent in
            var ancestor = parent
            while ancestor.path != "/" {
                if folders.contains(ancestor.path) { return nil }
                ancestor.deleteLastPathComponent()
            }
            return source
        }
    }

    private static func perform(_ items: [URL], verb: String, action: (URL) throws -> FileReversal?) throws -> [FileReversal] {
        var reversals: [FileReversal] = []
        var failures: [String] = []
        for item in items {
            do {
                if let reversal = try action(item) { reversals.append(reversal) }
            } catch {
                if let failure = error as? Failure { reversals.append(contentsOf: failure.reversals) }
                failures.append("\(item.lastPathComponent)（\(error.localizedDescription)）")
            }
        }
        if !failures.isEmpty {
            let message = L10n.text("有 %@ 個項目無法%@\n", String(describing: failures.count), verb)
            throw Failure(message + failures.joined(separator: "\n"), reversals: reversals)
        }
        return reversals
    }

    private static func posixError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
