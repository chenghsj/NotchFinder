import AppKit
import CoreServices
import Darwin
import Foundation
import SwiftUI

enum FinderTagColor: Int, CaseIterable, Codable, Hashable, Sendable {
    case none = 0
    case gray = 1
    case green = 2
    case purple = 3
    case blue = 4
    case yellow = 5
    case red = 6
    case orange = 7

    static let standardColorOrder: [Self] = [.red, .orange, .yellow, .green, .blue, .purple, .gray]
    static let paletteOrder: [Self] = [.red, .orange, .yellow, .green, .blue, .purple, .gray, .none]

    var title: String {
        switch self {
        case .none: L10n.text("無顏色")
        case .gray: L10n.text("灰色")
        case .green: L10n.text("綠色")
        case .purple: L10n.text("紫色")
        case .blue: L10n.text("藍色")
        case .yellow: L10n.text("黃色")
        case .red: L10n.text("紅色")
        case .orange: L10n.text("橙色")
        }
    }

    var defaultTagName: String {
        switch self {
        case .none: L10n.text("標籤")
        case .gray, .green, .purple, .blue, .yellow, .red, .orange: title
        }
    }

    var nsColor: NSColor {
        switch self {
        case .none: .tertiaryLabelColor
        case .gray: .systemGray
        case .green: .systemGreen
        case .purple: .systemPurple
        case .blue: .systemBlue
        case .yellow: .systemYellow
        case .red: .systemRed
        case .orange: .systemOrange
        }
    }

    var swiftUIColor: Color {
        Color(nsColor: nsColor)
    }

    func menuImage(size: CGFloat = 11) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let inset = rect.insetBy(dx: 1, dy: 1)
            let path = NSBezierPath(ovalIn: inset)
            if self == .none {
                NSColor.secondaryLabelColor.withAlphaComponent(0.65).setStroke()
                path.lineWidth = 1.2
                path.stroke()
            } else {
                self.nsColor.setFill()
                path.fill()
                NSColor.black.withAlphaComponent(0.14).setStroke()
                path.lineWidth = 0.5
                path.stroke()
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    static func inferred(from tagName: String) -> Self {
        switch tagName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "red", "紅色", "红色", "レッド": .red
        case "orange", "橙色", "オレンジ": .orange
        case "yellow", "黃色", "黄色", "イエロー": .yellow
        case "green", "綠色", "绿色", "グリーン": .green
        case "blue", "藍色", "蓝色", "ブルー": .blue
        case "purple", "紫色", "パープル": .purple
        case "gray", "grey", "灰色", "グレイ": .gray
        default: .none
        }
    }
}

struct FileTag: Identifiable, Equatable, Hashable, Codable, Sendable {
    var name: String
    var color: FinderTagColor

    var id: String { name }

    init(name: String, color: FinderTagColor = .none) {
        self.name = name
        self.color = color
    }
}

enum FinderTags {
    private static let userTagsXattr = "com.apple.metadata:_kMDItemUserTags"

    struct SystemTagEntry: Equatable, Sendable {
        let tag: FileTag
        let visibleInSidebar: Bool
    }

    static func checkedTagName(_ rawName: String) throws -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              !trimmed.contains("\0") else {
            throw LocalFileOperations.Failure(L10n.text("請輸入有效的標籤名稱"))
        }
        return trimmed
    }

    static func systemTags(
        finderDefaults: UserDefaults? = UserDefaults(suiteName: "com.apple.Finder"),
        syncedPreferencesURL: URL? = URL.libraryDirectory.appending(path: "SyncedPreferences/com.apple.finder.plist")
    ) -> [SystemTagEntry] {
        if let syncedPreferencesURL,
           let data = try? Data(contentsOf: syncedPreferencesURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let values = plist["values"] as? [String: Any],
           let dictWrapper = values["FinderTagDict"] as? [String: Any],
           let dictValue = dictWrapper["value"] as? [String: Any],
           let rawTags = dictValue["FinderTags"] as? [[String: Any]],
           !rawTags.isEmpty {
            var seen: Set<String> = []
            let parsed = rawTags.compactMap { item -> SystemTagEntry? in
                guard let name = (item["n"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty, seen.insert(name).inserted else { return nil }
                let code = (item["l"] as? Int) ?? FinderTagColor.inferred(from: name).rawValue
                let color = FinderTagColor(rawValue: code) ?? .inferred(from: name)
                let visible = (item["v"] as? Bool) ?? true
                return SystemTagEntry(tag: FileTag(name: name, color: color), visibleInSidebar: visible)
            }
            if !parsed.isEmpty { return parsed }
        }

        if let favorites = finderDefaults?.stringArray(forKey: "FavoriteTagNames"), favorites.count >= 2 {
            // Finder's FavoriteTagNames stores index 0 = None, followed by Red, Orange, Yellow, Green, Blue, Purple, Gray.
            let colors = FinderTagColor.standardColorOrder
            var seen: Set<String> = []
            var entries: [SystemTagEntry] = []
            for (offset, raw) in favorites.dropFirst().enumerated() {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, seen.insert(name).inserted else { continue }
                let color = colors.indices.contains(offset) ? colors[offset] : FinderTagColor.inferred(from: name)
                entries.append(SystemTagEntry(tag: FileTag(name: name, color: color), visibleInSidebar: true))
            }
            if !entries.isEmpty { return entries }
        }

        return FinderTagColor.standardColorOrder.map { color in
            SystemTagEntry(tag: FileTag(name: color.defaultTagName, color: color), visibleInSidebar: true)
        }
    }

    static func discoverSpotlightTags(limit: Int = 250) -> [FileTag] {
        let userTagsAttr = "kMDItemUserTags" as CFString
        let pathAttr = kMDItemPath as CFString
        guard let query = MDQueryCreate(nil, "kMDItemUserTags == \"*\"" as CFString, [pathAttr, userTagsAttr] as CFArray, nil) else {
            return []
        }
        MDQuerySetSearchScope(query, [kMDQueryScopeHome] as CFArray, 0)
        MDQuerySetMaxCount(query, limit)
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        defer { MDQueryStop(query) }

        var discovered: [String: FinderTagColor] = [:]
        var order: [String] = []
        let count = min(limit, MDQueryGetResultCount(query))
        for index in 0..<count {
            guard let pointer = MDQueryGetResultAtIndex(query, index) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(pointer).takeUnretainedValue()
            let path = MDItemCopyAttribute(item, pathAttr) as? String
            let rawXattrTags = path.map { readXattrEntries(atPath: $0) } ?? []
            if !rawXattrTags.isEmpty {
                for tag in rawXattrTags {
                    if discovered[tag.name] == nil {
                        order.append(tag.name)
                        discovered[tag.name] = tag.color
                    } else if discovered[tag.name] == FinderTagColor.none, tag.color != .none {
                        discovered[tag.name] = tag.color
                    }
                }
            } else if let names = MDItemCopyAttribute(item, userTagsAttr) as? [String] {
                for raw in names {
                    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, discovered[name] == nil else { continue }
                    order.append(name)
                    discovered[name] = .inferred(from: name)
                }
            }
        }
        return order.compactMap { name in
            discovered[name].map { FileTag(name: name, color: $0) }
        }
    }

    /// A file's tag names, as `tagNamesKey` reports them.
    ///
    /// The system looks them up one file at a time, which dominates reading a large folder where few
    /// files have tags. Listing a file's attribute names is several times cheaper and rules most out.
    static func tagNames(of url: URL, isSymbolicLink: Bool) -> [String] {
        // The system reports a symbolic link's tags from the file it points to.
        guard isSymbolicLink || mayHaveTags(url) else { return [] }
        return (try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
    }

    /// False when the file has neither tags nor Finder info, whose label the system reports as a tag.
    private static func mayHaveTags(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return true }
            return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 1_024) { names in
                guard let start = names.baseAddress else { return true }
                let length = listxattr(path, start, names.count, XATTR_NOFOLLOW)
                // The names did not fit, or the volume cannot list them. Let the system decide.
                guard length >= 0 else { return true }
                var name = start
                let end = start + length
                while name < end {
                    if strcmp(name, userTagsXattr) == 0 || strcmp(name, XATTR_FINDERINFO_NAME) == 0 { return true }
                    name += strlen(name) + 1
                }
                return false
            }
        }
    }

    static func readFileTags(at url: URL, knownNames: [String]? = nil,
                             fallbackColors: [String: FinderTagColor] = [:]) -> [FileTag] {
        // Listing URLs can retain prefetched tag names across undo, redo, or an external edit.
        let names = knownNames ?? ((try? URL(fileURLWithPath: url.path)
            .resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? [])
        guard !names.isEmpty else { return [] }

        let xattrEntries = readXattrEntries(atPath: url.path)
        var xattrColors: [String: FinderTagColor] = [:]
        for entry in xattrEntries where xattrColors[entry.name] == nil || entry.color != .none {
            xattrColors[entry.name] = entry.color
        }

        var seen: Set<String> = []
        return names.compactMap { raw -> FileTag? in
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            let xattrColor = xattrColors[name]
            let color: FinderTagColor
            if let xattrColor, xattrColor != .none {
                color = xattrColor
            } else if let configured = fallbackColors[name], configured != .none {
                color = configured
            } else {
                color = xattrColor ?? fallbackColors[name] ?? .inferred(from: name)
            }
            return FileTag(name: name, color: color)
        }
    }

    /// Applies the change from `old` to `new` to a file's current tags, leaving alone what was edited elsewhere since.
    static func replacing(_ old: [FileTag], with new: [FileTag], in current: [FileTag]) -> [FileTag] {
        guard current != old else { return new }
        func colors(_ tags: [FileTag]) -> [String: FinderTagColor] {
            Dictionary(tags.map { ($0.name, $0.color) }) { first, _ in first }
        }
        let before = colors(old), after = colors(new), present = colors(current)
        let kept = current.compactMap { tag -> FileTag? in
            guard let oldColor = before[tag.name] else { return tag }
            guard let newColor = after[tag.name] else { return nil }
            return tag.color == oldColor ? FileTag(name: tag.name, color: newColor) : tag
        }
        return kept + new.filter { before[$0.name] == nil && present[$0.name] == nil }
    }

    static func folderColor(for url: URL, fallbackColors: [String: FinderTagColor] = [:]) -> FinderTagColor? {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .tagNamesKey])
        guard values?.isDirectory == true, values?.isPackage != true,
              let names = values?.tagNames, !names.isEmpty else { return nil }
        return readFileTags(at: url, knownNames: names, fallbackColors: fallbackColors)
            .last(where: { $0.color != .none })?.color
    }

    static func writeFileTags(_ tags: [FileTag], to url: URL) throws {
        var seen: Set<String> = []
        let unique = tags.filter { !$0.name.isEmpty && seen.insert($0.name).inserted }
        if unique.isEmpty {
            try (url as NSURL).setResourceValue(nil, forKey: .tagNamesKey)
            try? (url as NSURL).setResourceValue(NSNumber(value: 0), forKey: .labelNumberKey)
            (url as NSURL).removeAllCachedResourceValues()
            return
        }

        try (url as NSURL).setResourceValue(unique.map(\.name), forKey: .tagNamesKey)
        let encodedStrings = unique.map { "\($0.name)\n\($0.color.rawValue)" }
        let plistData = try PropertyListSerialization.data(fromPropertyList: encodedStrings, format: .binary, options: 0)
        try url.withUnsafeFileSystemRepresentation { fsPath in
            guard let fsPath else { throw CocoaError(.fileWriteInvalidFileName) }
            let status = plistData.withUnsafeBytes { buffer in
                setxattr(fsPath, userTagsXattr, buffer.baseAddress, plistData.count, 0, XATTR_NOFOLLOW)
            }
            if status != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        let primaryLabel = unique.last(where: { $0.color != .none })?.color.rawValue ?? 0
        try? (url as NSURL).setResourceValue(NSNumber(value: primaryLabel), forKey: .labelNumberKey)
        (url as NSURL).removeAllCachedResourceValues()
    }

    private static func readXattrEntries(atPath path: String) -> [FileTag] {
        let length = path.withCString { cPath in
            getxattr(cPath, userTagsXattr, nil, 0, 0, XATTR_NOFOLLOW)
        }
        guard length > 0, length <= 64 * 1024 else { return [] }
        var buffer = Data(count: length)
        let readCount = path.withCString { cPath in
            buffer.withUnsafeMutableBytes { rawBuffer in
                getxattr(cPath, userTagsXattr, rawBuffer.baseAddress, length, 0, XATTR_NOFOLLOW)
            }
        }
        guard readCount == length,
              let strings = (try? PropertyListSerialization.propertyList(from: buffer, format: nil)) as? [String] else {
            return []
        }
        return strings.compactMap(parseXattrTag(_:))
    }

    private static func parseXattrTag(_ raw: String) -> FileTag? {
        if let newline = raw.lastIndex(of: "\n") {
            let name = String(raw[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let codeText = raw[raw.index(after: newline)...]
            if let code = Int(codeText), let color = FinderTagColor(rawValue: code) {
                return FileTag(name: name, color: color == .none ? .inferred(from: name) : color)
            }
            return FileTag(name: name, color: .inferred(from: name))
        }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return FileTag(name: name, color: .inferred(from: name))
    }
}
