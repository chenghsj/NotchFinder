import Foundation
import UniformTypeIdentifiers

struct FileEntry: Identifiable, Equatable, Sendable {
    enum FileKind: Equatable, Sendable {
        case folder, file, systemDescription(String)

        var title: String {
            switch self {
            case .folder: L10n.text("資料夾")
            case .file: L10n.text("檔案")
            case .systemDescription(let description): description
            }
        }
    }

    enum MediaThumbnailKind: Equatable, Sendable {
        case image, video
    }

    private static let fallbackVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "mpeg", "mpg", "ts", "mts", "wmv", "flv", "3gp"
    ]
    private static let fallbackImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "bmp", "tif", "tiff", "avif", "svg", "psd", "dng", "raw", "ico"
    ]

    let url: URL
    let name: String
    let isFolder: Bool
    let isSymbolicLink: Bool
    let fileKind: FileKind
    let fileSize: Int64
    let modified: Date
    let added: Date
    var lastUsed = Date.distantPast
    var tags: [FileTag] = []

    func matches(_ query: String) -> Bool {
        if name.localizedStandardContains(query) { return true }
        let filename = url.lastPathComponent
        if filename != name && filename.localizedStandardContains(query) { return true }
        return tags.contains { $0.name.localizedStandardContains(query) }
    }

    var id: URL { url }
    var kind: String { fileKind.title }
    var canExpand: Bool { isFolder && !isSymbolicLink }
    var folderTagColor: FinderTagColor? {
        isFolder ? tags.last(where: { $0.color != .none })?.color : nil
    }
    var mediaThumbnailKind: MediaThumbnailKind? {
        Self.mediaThumbnailKind(for: url, isFolder: isFolder)
    }
    var supportsMediaThumbnail: Bool { mediaThumbnailKind != nil }

    static func mediaThumbnailKind(for url: URL, isFolder: Bool) -> MediaThumbnailKind? {
        guard !isFolder else { return nil }
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .movie) || type.conforms(to: .video) {
                return .video
            }
            if type.conforms(to: .image) {
                return .image
            }
        }
        if fallbackVideoExtensions.contains(ext) { return .video }
        if fallbackImageExtensions.contains(ext) { return .image }
        return nil
    }
}

extension FileEntry {
    /// A placeholder until the item is read from disk.
    init(unreadItemAt url: URL) {
        self.init(url: url, name: url.lastPathComponent, isFolder: url.hasDirectoryPath, isSymbolicLink: false,
                  fileKind: url.hasDirectoryPath ? .folder : .file, fileSize: -1, modified: .distantPast, added: .distantPast)
    }
}

enum BrowserEdit: Equatable {
    case createFolder, rename(URL), renameItems([URL]), goToFolder, createTag(Set<URL>), renameTag(String)

    var title: String {
        switch self {
        case .createFolder: L10n.text("新增資料夾")
        case .rename: L10n.text("重新命名")
        case .renameItems(let items): L10n.text("重新命名 %@ 個項目", String(describing: items.count))
        case .goToFolder: L10n.text("前往資料夾")
        case .createTag: L10n.text("新增標籤")
        case .renameTag: L10n.text("重新命名標籤")
        }
    }

    var placeholder: String {
        switch self {
        case .goToFolder: L10n.text("資料夾路徑")
        case .createTag, .renameTag: L10n.text("標籤名稱")
        case .createFolder, .rename, .renameItems: L10n.text("名稱")
        }
    }

    var showsTagColorPicker: Bool {
        switch self {
        case .createTag, .renameTag: true
        case .createFolder, .rename, .renameItems, .goToFolder: false
        }
    }
}
