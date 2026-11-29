import Darwin
import Foundation

extension FileInfoView {
    struct Metadata: Sendable {
        let title: String
        let kind: String
        let locationPath: String
        let originalPath: String?
        let created: Date?
        let modified: Date?
        let isFolder: Bool
        let directBytes: Int64?
        let canToggleLock: Bool
        let isLocked: Bool
    }

    struct SizeCalculation: Equatable, Sendable {
        let bytes: Int64
        let itemCount: Int
        let isComplete: Bool
    }

    nonisolated static func readMetadata(for urls: [URL], includeOriginalPath: Bool) -> Metadata {
        let keys: Set<URLResourceKey> = [
            .localizedNameKey, .localizedTypeDescriptionKey, .isDirectoryKey, .isPackageKey,
            .isSymbolicLinkKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey,
            .isUserImmutableKey
        ]
        if urls.count == 1, let url = urls.first {
            let values = try? url.resourceValues(forKeys: keys)
            let isFolder = values?.isDirectory == true && values?.isPackage != true && values?.isSymbolicLink != true
            let title = url.path == "/"
                ? L10n.text("根目錄")
                : ((values?.localizedName) ?? url.lastPathComponent)
            let kind = values?.localizedTypeDescription
                ?? (isFolder ? L10n.text("資料夾") : L10n.text("檔案"))
            let parent = url.path == "/" ? "/" : url.deletingLastPathComponent().path
            let original = includeOriginalPath ? FileTrash.current.originalURL(for: url)?.path : nil
            var st = stat()
            let canLock = lstat(url.path, &st) == 0 && st.st_uid == geteuid()
            return Metadata(
                title: title,
                kind: kind,
                locationPath: parent,
                originalPath: original,
                created: values?.creationDate,
                modified: values?.contentModificationDate,
                isFolder: isFolder,
                directBytes: isFolder ? nil : values?.fileSize.map(Int64.init),
                canToggleLock: canLock,
                isLocked: values?.isUserImmutable == true
            )
        }

        let parents = Set(urls.map { $0.deletingLastPathComponent().standardizedFileURL.path })
        let commonParent = parents.count == 1 ? (parents.first ?? "") : ""
        let kinds = Set(urls.map { url -> String in
            let values = try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey, .isDirectoryKey, .isPackageKey])
            if let description = values?.localizedTypeDescription { return description }
            return (values?.isDirectory == true && values?.isPackage != true) ? L10n.text("資料夾") : L10n.text("檔案")
        })
        let kindSummary = kinds.count == 1 ? (kinds.first ?? L10n.text("項目")) : L10n.text("多種種類")
        return Metadata(
            title: L10n.text("%@ 個項目", urls.count.formatted(.number.locale(L10n.locale))),
            kind: kindSummary,
            locationPath: commonParent,
            originalPath: nil,
            created: nil,
            modified: nil,
            isFolder: true,
            directBytes: nil,
            canToggleLock: false,
            isLocked: false
        )
    }

    nonisolated static func computeTotalSize(of urls: [URL]) -> SizeCalculation {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        var bytes: Int64 = 0
        var count = 0
        let manager = FileManager.default

        for root in urls {
            if Task.isCancelled { break }
            let values = try? root.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true {
                count += 1
                bytes += Int64(values?.fileSize ?? 0)
                continue
            }
            if values?.isDirectory == true {
                count += 1
                guard let enumerator = manager.enumerator(
                    at: root,
                    includingPropertiesForKeys: Array(keys),
                    options: [],
                    errorHandler: { _, _ in true }
                ) else { continue }
                for case let child as URL in enumerator {
                    if Task.isCancelled { return SizeCalculation(bytes: bytes, itemCount: count, isComplete: false) }
                    let childValues = try? child.resourceValues(forKeys: keys)
                    if childValues?.isSymbolicLink == true {
                        enumerator.skipDescendants()
                        count += 1
                        continue
                    }
                    count += 1
                    if childValues?.isRegularFile == true {
                        bytes += Int64(childValues?.fileSize ?? childValues?.totalFileAllocatedSize ?? 0)
                    }
                }
            } else {
                count += 1
                bytes += Int64(values?.fileSize ?? values?.totalFileAllocatedSize ?? 0)
            }
        }
        return SizeCalculation(bytes: bytes, itemCount: count, isComplete: !Task.isCancelled)
    }
}
