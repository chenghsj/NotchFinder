import AppKit
import UniformTypeIdentifiers

struct ClipboardSnapshot: Sendable {
    let contents: ClipboardContents
    let changeCount: Int
    let copiedAt = Date.now
}

/// The styled representations an app offered next to a copied string.
struct ClipboardTextFormats: Codable, Equatable, Sendable {
    /// Larger representations are dropped so one styled copy cannot crowd out the history.
    static let maxBytes = 4 * 1024 * 1024

    var rtf: Data?
    var html: Data?

    var isEmpty: Bool { rtf == nil && html == nil }
    var byteCount: Int { (rtf?.count ?? 0) + (html?.count ?? 0) }

    @MainActor
    init(from pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) {
        func data(_ type: NSPasteboard.PasteboardType) -> Data? {
            guard types.contains(type), let data = pasteboard.data(forType: type),
                  !data.isEmpty, data.count <= Self.maxBytes else { return nil }
            return data
        }
        rtf = data(.rtf)
        html = data(.html)
    }

    init(rtf: Data? = nil, html: Data? = nil) {
        self.rtf = rtf
        self.html = html
    }
}

enum ClipboardContents: Codable, Equatable, Sendable {
    case files([URL])
    case text(String)
    /// Text copied with its RTF or HTML, so pasting it back keeps the formatting.
    case richText(String, ClipboardTextFormats)
    case image(type: String, data: Data)
    case empty

    var hasFiles: Bool {
        if case .files = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .files(let urls):
            if urls.count == 1, let first = urls.first { return first.lastPathComponent }
            return L10n.text("%@ 個檔案或資料夾", String(describing: urls.count))
        case .text(let text), .richText(let text, _):
            return text.prefix(160).split(whereSeparator: \.isNewline).first.map(String.init) ?? L10n.text("文字")
        case .image:
            return L10n.text("圖片")
        case .empty:
            return L10n.text("剪貼簿")
        }
    }

    var symbol: String {
        switch self {
        case .files: "doc.on.doc"
        case .text: "doc.text"
        case .richText: "doc.richtext"
        case .image: "photo"
        case .empty: "clipboard"
        }
    }

    var byteCount: Int {
        switch self {
        case .files(let urls): urls.reduce(0) { $0 + $1.absoluteString.utf8.count }
        case .text(let text): text.utf8.count
        case .richText(let text, let formats): text.utf8.count + formats.byteCount
        case .image(_, let data): data.count
        case .empty: 0
        }
    }

    func matches(_ query: String) -> Bool {
        switch self {
        case .files(let urls): urls.contains { $0.path.localizedStandardContains(query) }
        case .text(let text), .richText(let text, _): text.localizedStandardContains(query)
        case .image, .empty: title.localizedStandardContains(query)
        }
    }

    @MainActor
    static func read(from pasteboard: NSPasteboard, allowImageFallback: Bool = true) -> Self {
        let types = pasteboard.types ?? []
        if types.contains(.fileURL) {
            let urls = fileURLs(from: pasteboard)
            if !urls.isEmpty { return .files(urls) }
        }
        if let text = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL),
           !text.isEmpty {
            let formats = ClipboardTextFormats(from: pasteboard, types: types)
            return formats.isEmpty ? .text(text) : .richText(text, formats)
        }
        let images = [.png, .tiff] + types.filter { UTType($0.rawValue)?.conforms(to: .image) == true }
        if let type = images.first(where: types.contains), let data = pasteboard.data(forType: type) {
            return .image(type: type.rawValue, data: data)
        }
        if allowImageFallback, let tiff = NSImage(pasteboard: pasteboard)?.tiffRepresentation {
            if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                return .image(type: NSPasteboard.PasteboardType.png.rawValue, data: png)
            }
            return .image(type: NSPasteboard.PasteboardType.tiff.rawValue, data: tiff)
        }
        return .empty
    }

    @MainActor
    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    @MainActor
    func write(to pasteboard: NSPasteboard) -> Bool {
        guard self != .empty else { return false }
        pasteboard.clearContents()
        switch self {
        case .files(let urls): return pasteboard.writeObjects(urls.map { $0 as NSURL })
        case .text(let text): return pasteboard.setString(text, forType: .string)
        case .richText(let text, let formats):
            // Styled types go first: apps paste the richest type they understand.
            if let rtf = formats.rtf { pasteboard.setData(rtf, forType: .rtf) }
            if let html = formats.html { pasteboard.setData(html, forType: .html) }
            return pasteboard.setString(text, forType: .string)
        case .image(let type, let data): return pasteboard.setData(data, forType: .init(type))
        case .empty: return false
        }
    }
}
