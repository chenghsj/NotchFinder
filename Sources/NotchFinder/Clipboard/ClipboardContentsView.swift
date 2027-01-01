import ImageIO
import SwiftUI

struct ClipboardContentsView: View {
    private enum Filter: CaseIterable {
        case all, text, images, files

        var title: String {
            switch self {
            case .all: L10n.text("所有類型")
            case .text: L10n.text("文字")
            case .images: L10n.text("圖片")
            case .files: L10n.text("檔案")
            }
        }

        func includes(_ contents: ClipboardContents) -> Bool {
            switch (self, contents) {
            case (.all, _), (.text, .text), (.text, .richText), (.files, .files): true
            case (.images, _): contents.imageData != nil
            default: false
            }
        }
    }

    let rows: [ClipboardHistory.Row]
    let history: ClipboardHistory
    @Bindable var panelSearch: PanelSearch
    let interfaceSize: FileDisplaySize
    let fontStyle: PanelFontStyle
    @Binding var listWidth: Double?
    let clipboardPaste: ClipboardPaste
    @State private var selectedID: ClipboardHistory.Row.ID?
    @State private var filter: Filter = .all
    @State private var matches: ClipboardSearch.Matches?

    private var thumbnailSide: CGFloat { interfaceSize.row.icon + 4 }

    var body: some View {
        let candidates = rows.filter { filter.includes($0.contents) }
        let search = ClipboardSearch(query: panelSearch.query, rows: candidates)
        let visibleRows = search.visibleRows(in: candidates, using: matches)
        let selected = visibleRows?.first { $0.id == selectedID } ?? visibleRows?.first

        VStack(spacing: 0) {
            searchBar
            Divider()
            if history.isWaitingForAccess || history.storageFailed {
                HStack {
                    Label(history.storageFailed ? L10n.text("無法存取本機剪貼簿歷史") : L10n.text("允許剪貼簿存取後，即可自動更新內容。"),
                          systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if history.isWaitingForAccess {
                        Button(L10n.text("重新整理剪貼簿"), action: history.refreshPreview)
                            .buttonStyle(.bordered)
                    }
                }
                .font(.system(size: interfaceSize.panelText - 1))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
            }
            if let visibleRows, let selected {
                ClipboardSplitView(listWidth: $listWidth, textSize: interfaceSize.panelText) {
                    historyList(visibleRows, selected: selected)
                } preview: { paneWidth in
                    VStack(spacing: 0) {
                        previewActions(for: selected)
                        Divider()
                        ClipboardItemPreview(row: selected, textSize: interfaceSize.panelText, paneWidth: paneWidth)
                            .id(selected.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else if visibleRows == nil {
                ProgressView(L10n.text("載入中…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(rows.isEmpty ? L10n.text("剪貼簿沒有內容") : L10n.text("找不到符合的項目"),
                                       systemImage: rows.isEmpty ? "clipboard" : "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            footer(count: visibleRows?.count)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .font(.system(size: interfaceSize.panelText))
        .task(id: search) {
            guard visibleRows == nil,
                  let result = try? await search.run(in: candidates), !Task.isCancelled else { return }
            matches = result
        }
        .onChange(of: selected?.id) { _, id in clipboardPaste.clearFeedback(except: id) }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            if panelSearch.isVisible {
                searchField
            } else {
                Spacer(minLength: 0)
                Button(L10n.text("搜尋剪貼簿"), systemImage: "magnifyingglass", action: panelSearch.focus)
                    .labelStyle(.iconOnly)
            }
            Picker(L10n.text("類型"), selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            PanelTextField(text: $panelSearch.query, purpose: .search(focused: $panelSearch.isFocused),
                           placeholder: L10n.text("搜尋剪貼簿"), textSize: interfaceSize.panelText,
                           fontStyle: fontStyle)
                .frame(maxWidth: .infinity)
            if !panelSearch.query.isEmpty {
                Button(L10n.text("清除搜尋"), systemImage: "xmark.circle.fill", action: panelSearch.clearOrHide)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary, in: .rect(cornerRadius: 7))
    }

    private func historyList(_ visibleRows: [ClipboardHistory.Row], selected: ClipboardHistory.Row) -> some View {
        let calendar = Calendar.current
        let pinnedRows = visibleRows.filter(\.isPinned)
        let unpinnedRows = visibleRows.filter { !$0.isPinned }
        let groups = Dictionary(grouping: unpinnedRows) { calendar.startOfDay(for: $0.copiedAt) }
        return List(selection: Binding(get: { selected.id as ClipboardHistory.Row.ID? }, set: { selectedID = $0 })) {
            if !pinnedRows.isEmpty {
                Section {
                    ForEach(pinnedRows) { row in
                        historyRow(row)
                    }
                } header: {
                    Text(L10n.text("已釘選"))
                }
            }
            ForEach(groups.keys.sorted(by: >), id: \.self) { day in
                Section {
                    ForEach(groups[day, default: []]) { row in
                        historyRow(row)
                    }
                } header: {
                    if calendar.isDateInToday(day) { Text(L10n.text("今天")) }
                    else if calendar.isDateInYesterday(day) { Text(L10n.text("昨天")) }
                    else { Text(day.formatted(.dateTime.year().month().day().locale(L10n.locale))) }
                }
            }
        }
        .contextMenu(forSelectionType: ClipboardHistory.Row.ID.self) { ids in
            if let row = visibleRows.first(where: { ids.contains($0.id) }) {
                if let destination = clipboardPaste.destination(for: row) {
                    Button(L10n.text("貼上")) { use(row) }
                        .disabled(!destination.isAvailable)
                }
                Button(L10n.text("複製")) { clipboardPaste.copy(row) }
                let pin = history.pinAvailability(for: row)
                if pin != .unavailable || history.canDelete(row) {
                    Divider()
                }
                if pin != .unavailable {
                    Button(row.isPinned ? L10n.text("取消釘選") : L10n.text("釘選"),
                           systemImage: row.isPinned ? "pin.slash" : "pin") {
                        history.togglePin(row)
                    }
                    .disabled(pin == .atCapacity)
                }
                if history.canDelete(row) {
                    Button(L10n.text("刪除"), systemImage: "trash", role: .destructive) {
                        history.delete(row)
                    }
                }
            }
        } primaryAction: { ids in
            if let row = visibleRows.first(where: { ids.contains($0.id) }) {
                use(row)
            }
        }
        .onKeyPress(.return) {
            guard clipboardPaste.destination(for: selected)?.isAvailable == true else { return .ignored }
            use(selected)
            return .handled
        }
        .onDeleteCommand {
            if history.canDelete(selected) {
                history.delete(selected)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(.primary.opacity(0.035))
        .accessibilityLabel(L10n.text("剪貼簿項目"))
    }

    private func historyRow(_ row: ClipboardHistory.Row) -> some View {
        HStack(spacing: 8) {
            thumbnail(row)
                .frame(width: thumbnailSide, height: thumbnailSide)
                .accessibilityHidden(true)
            Text(row.contents.title)
                .lineLimit(1)
                .truncationMode(.tail)
            if row.isPinned {
                Spacer(minLength: 0)
                Image(systemName: "pin.fill")
                    .font(.system(size: max(9, interfaceSize.panelText - 3)))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(L10n.text("已釘選"))
            }
        }
        .frame(minHeight: max(interfaceSize.row.height, thumbnailSide + 4))
        .tag(row.id)
    }

    @ViewBuilder
    private func thumbnail(_ row: ClipboardHistory.Row) -> some View {
        let icon = Image(systemName: row.contents.symbol)
            .font(.system(size: interfaceSize.row.icon))
            .foregroundStyle(.secondary)
        if let data = row.contents.imageData {
            ClipboardThumbnail(data: data, id: row.id, maxPixels: Int(thumbnailSide * 2)) { image in
                Image(decorative: image, scale: 2)
                    .resizable()
                    .scaledToFit()
                    .clipShape(.rect(cornerRadius: 4))
            } placeholder: { _ in icon }
        } else {
            icon
        }
    }

    private func use(_ row: ClipboardHistory.Row) {
        selectedID = row.id
        Task { await clipboardPaste.paste(row, copyIfNoDestination: true) }
    }

    private func previewActions(for row: ClipboardHistory.Row) -> some View {
        let pin = history.pinAvailability(for: row)
        return VStack(alignment: .trailing, spacing: 5) {
            HStack(spacing: 8) {
                if pin != .unavailable {
                    let pinTitle = row.isPinned ? L10n.text("取消釘選") : L10n.text("釘選")
                    Button(pinTitle, systemImage: row.isPinned ? "pin.slash" : "pin") {
                        history.togglePin(row)
                    }
                    .disabled(pin == .atCapacity)
                    .labelStyle(.iconOnly)
                    .help(pinTitle)
                }

                if history.canDelete(row) {
                    Button(L10n.text("刪除"), systemImage: "trash", role: .destructive) {
                        history.delete(row)
                    }
                    .labelStyle(.iconOnly)
                    .help(L10n.text("刪除"))
                }

                Spacer(minLength: 0)

                Button(L10n.text("複製"), systemImage: "doc.on.doc") { clipboardPaste.copy(row) }
                    .fixedSize()

                if let destination = clipboardPaste.destination(for: row) {
                    let title = switch destination {
                    case .folder: L10n.text("貼到資料夾")
                    case .application(let name): L10n.text("貼到 %@", name)
                    }
                    Button {
                        use(row)
                    } label: {
                        Text(title).lineLimit(1).truncationMode(.tail)
                    }
                    .disabled(!destination.isAvailable)
                    .help(title)
                }
            }
            .buttonStyle(.bordered)

            if pin == .atCapacity {
                Text(L10n.text("釘選空間已滿，請先取消其他項目的釘選。"))
                    .foregroundStyle(.secondary)
            }
            if let feedback = clipboardPaste.feedback(for: row.id)?.message {
                Text(feedback)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(feedback)
            }
        }
        .font(.system(size: interfaceSize.panelText - 1))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func footer(count: Int?) -> some View {
        HStack(spacing: 9) {
            if let count {
                Text(L10n.text("%@ 個項目", count.formatted(.number.locale(L10n.locale))))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .modifier(PanelFooterStyle(textSize: interfaceSize.panelText - 1))
    }
}

private struct ClipboardSplitView<ListContent: View, Preview: View>: View {
    @Binding var listWidth: Double?
    let textSize: CGFloat
    @ViewBuilder let list: ListContent
    @ViewBuilder let preview: (CGFloat) -> Preview
    @GestureState private var dragOffset = 0.0
    private let dividerWidth: CGFloat = 7

    var body: some View {
        GeometryReader { geometry in
            let available = max(0, Double(geometry.size.width - dividerWidth))
            let minimum = min(122, available / 2)
            let previewMinimum = max(180, Double(textSize) * 10)
            let limits = minimum...max(minimum, available - previewMinimum)
            let defaultWidth = min(280, max(122, available * 0.36))
            let baseWidth = clampedListWidth(listWidth ?? defaultWidth, to: limits)
            let width = clampedListWidth(baseWidth + dragOffset, to: limits)
            let paneWidth = available - width

            HStack(spacing: 0) {
                list.frame(width: width)
                divider(width: width, baseWidth: baseWidth, limits: limits)
                preview(paneWidth).frame(width: paneWidth)
            }
        }
    }

    private func divider(width: Double, baseWidth: Double, limits: ClosedRange<Double>) -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .frame(width: dividerWidth)
            .contentShape(.rect)
            .columnResizePointer()
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .updating($dragOffset) { drag, offset, _ in offset = Double(drag.translation.width) }
                    .onEnded { drag in
                        let adjusted = clampedListWidth(baseWidth + Double(drag.translation.width), to: limits)
                        if adjusted != baseWidth { listWidth = adjusted }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.text("剪貼簿清單寬度"))
            .accessibilityValue(L10n.text("%@ 點", String(describing: Int(width.rounded()))))
            .accessibilityAdjustableAction { direction in
                let adjusted: Double
                switch direction {
                case .increment: adjusted = clampedListWidth(width + 10, to: limits)
                case .decrement: adjusted = clampedListWidth(width - 10, to: limits)
                @unknown default: return
                }
                if adjusted != width { listWidth = adjusted }
            }
    }

    private func clampedListWidth(_ width: Double, to limits: ClosedRange<Double>) -> Double {
        min(limits.upperBound, max(limits.lowerBound, width))
    }
}

private struct ClipboardItemPreview: View {
    let row: ClipboardHistory.Row
    let textSize: CGFloat
    let paneWidth: CGFloat
    @State private var dimensions: String?
    @State private var styled: (id: ClipboardHistory.Row.ID, text: AttributedString)?
    private let contentPadding: CGFloat = 12

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                preview
                VStack(alignment: .leading, spacing: 0) {
                    Text(L10n.text("項目資訊"))
                        .font(.system(size: textSize - 1, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 5)
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 7) {
                        switch row.contents {
                        case .text:
                            info(L10n.text("種類"), L10n.text("文字"))
                            info(L10n.text("大小"), size)
                        case .richText(_, let formats):
                            info(L10n.text("種類"), L10n.text(formats.image == nil ? "格式化文字" : "文字與圖片"))
                            if let dimensions { info(L10n.text("尺寸"), dimensions) }
                            info(L10n.text("大小"), size)
                        case .image:
                            info(L10n.text("種類"), L10n.text("圖片"))
                            if let dimensions { info(L10n.text("尺寸"), dimensions) }
                            info(L10n.text("大小"), size)
                        case .files(let urls):
                            info(L10n.text("種類"), L10n.text("檔案"))
                            info(L10n.text("項目數量"), urls.count.formatted(.number.locale(L10n.locale)))
                        case .empty:
                            EmptyView()
                        }
                        info(L10n.text("複製時間"), row.copiedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.locale)))
                    }
                    .font(.system(size: textSize - 1))
                    .padding(8)
                    .background(.primary.opacity(0.045), in: .rect(cornerRadius: 7))
                }
            }
            .padding(contentPadding)
        }
        .task(id: row.id) {
            if case .richText(_, let formats) = row.contents, formats.rtf != nil || formats.html != nil {
                let id = row.id, size = textSize
                let text = await Task.detached(priority: .userInitiated) {
                    let styled = formats.rtf.flatMap { ClipboardStyledText.sanitized(rtf: $0, limit: 20_000) }
                        ?? formats.html.flatMap { ClipboardStyledText.styled(html: $0, limit: 20_000) }
                    return styled.map { ClipboardStyledText.attributed($0, baseSize: size) }
                }.value
                if !Task.isCancelled, let text { styled = (id, text) }
            }
            guard let data = row.contents.imageData else { return dimensions = nil }
            let size = await ClipboardImage.shared.dimensions(data, id: row.id)
            if !Task.isCancelled { dimensions = size }
        }
    }

    @ViewBuilder
    private var preview: some View {
        switch row.contents {
        case .richText(let text, let formats):
            Group {
                if let styled, styled.id == row.id { Text(styled.text) } else { Text(String(text.prefix(20_000))) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let image = formats.image { imagePreview(image) }
        case .text(let text):
            Text(String(text.prefix(20_000)))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .files(let urls):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(urls.indices, id: \.self) { index in
                    let url = urls[index]
                    Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "doc")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(url.path)
                }
            }
        case .image(_, let data):
            imagePreview(data)
        case .empty:
            EmptyView()
        }
    }

    private func imagePreview(_ data: Data) -> some View {
            ClipboardThumbnail(data: data, id: row.id, maxPixels: 1000) { image in
                // A legacy scrollbar narrows the image. Reserve its height using the full pane
                // so showing the scrollbar cannot shrink the document enough to hide it again.
                let width = max(0, paneWidth - 2 * contentPadding)
                let height = min(240, width * CGFloat(image.height) / CGFloat(image.width))
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
                    .clipShape(.rect(cornerRadius: 8))
                    .accessibilityLabel(L10n.text("剪貼簿圖片"))
            } placeholder: { failed in
                if failed {
                    Label(L10n.text("無法預覽此圖片"), systemImage: "photo")
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView().accessibilityLabel(L10n.text("載入中…"))
                }
            }
    }

    private var size: String {
        Int64(row.contents.byteCount).formatted(.byteCount(style: .file).locale(L10n.locale))
    }

    private func info(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

private struct ClipboardThumbnail<Content: View, Placeholder: View>: View {
    let data: Data
    let id: ClipboardHistory.Row.ID
    let maxPixels: Int
    @ViewBuilder let content: (CGImage) -> Content
    @ViewBuilder let placeholder: (Bool) -> Placeholder
    @State private var resolved: (key: String, image: CGImage?)?

    var body: some View {
        let key = ClipboardImage.cacheKey(id, maxPixels)
        let current = resolved?.key == key ? resolved : nil
        let image = current?.image ?? ClipboardImage.cachedThumbnail(for: key)
        Group {
            if let image { content(image) } else { placeholder(current != nil) }
        }
        .task(id: key) {
            guard current == nil else { return }
            let loaded: CGImage?
            if let image { loaded = image }
            else { loaded = await ClipboardImage.shared.thumbnail(data, id: id, maxPixels: maxPixels) }
            if !Task.isCancelled { resolved = (key, loaded) }
        }
    }
}

actor ClipboardImage {
    static let shared = ClipboardImage()
    private final class CachedImage {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    nonisolated(unsafe) private static let thumbnails: NSCache<NSString, CachedImage> = {
        let cache = NSCache<NSString, CachedImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private let dimensionsCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 128
        return cache
    }()

    static func cacheKey(_ id: ClipboardHistory.Row.ID, _ maxPixels: Int) -> String {
        "\(id.cacheKey):\(maxPixels)"
    }

    static func cachedThumbnail(for key: String) -> CGImage? {
        thumbnails.object(forKey: key as NSString)?.image
    }

    func thumbnail(_ data: Data, id: ClipboardHistory.Row.ID, maxPixels: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = Self.cacheKey(id, maxPixels)
        if let cached = Self.cachedThumbnail(for: key) { return cached }
        guard let source = source(data),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels
              ] as CFDictionary) else { return nil }
        let cost = max(1, image.bytesPerRow * image.height)
        Self.thumbnails.setObject(CachedImage(image), forKey: key as NSString, cost: cost)
        return image
    }

    func dimensions(_ data: Data, id: ClipboardHistory.Row.ID) -> String? {
        let key = id.cacheKey as NSString
        if let cached = dimensionsCache.object(forKey: key) { return cached as String }
        guard let source = source(data),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let text = "\(width) × \(height)"
        dimensionsCache.setObject(text as NSString, forKey: key)
        return text
    }

    private func source(_ data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }
}

/// Turns copied RTF or HTML into text the preview can show on the panel's own background.
enum ClipboardStyledText {
    /// Reads HTML as a tree and keeps bold, italic, underline, strikethrough, monospace,
    /// headings, links and line structure. Nothing is loaded: the system HTML importer
    /// would fetch remote images, so it is not used.
    static func styled(html: Data, limit: Int) -> NSAttributedString? {
        guard let source = String(data: html, encoding: .utf8) ?? String(data: html, encoding: .utf16),
              !nestsTooDeeply(source) else { return nil }
        return onLargeStack {
            guard let document = try? XMLDocument(xmlString: source,
                                                  options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
                  let root = document.rootElement() else { return nil }
            let builder = HTMLText(limit: limit)
            builder.append(root, style: .init())
            return builder.result
        }
    }

    /// The system's parser calls itself for every level of tags, and a few thousand levels overflow the stack of a
    /// background thread. This stack fits as many as `ClipboardTextFormats.maxBytes` allows. Only the part in use takes memory.
    private static func onLargeStack(_ work: @escaping () -> NSAttributedString?) -> NSAttributedString? {
        nonisolated(unsafe) let work = work
        nonisolated(unsafe) var result: NSAttributedString?
        let finished = DispatchSemaphore(value: 0)
        let thread = Thread {
            autoreleasepool { result = work() }
            finished.signal()
        }
        thread.stackSize = 512 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
        finished.wait()
        return result
    }

    /// Whether the tags nest deeper than in any ordinary page. The parser takes minutes for large pages like that.
    /// Broken tags can hide levels from this check, which then costs time but is still safe.
    static func nestsTooDeeply(_ html: String, limit: Int = 200) -> Bool {
        var html = html
        return html.withUTF8 { bytes in
            var open: [String] = [], index = 0
            func skip(to end: String) {
                while index < bytes.count, !bytes[index...].starts(with: end.utf8) { index += 1 }
            }
            while open.count <= limit, index < bytes.count {
                index += 1
                guard bytes[index - 1] == UInt8(ascii: "<"), index < bytes.count else { continue }
                if bytes[index...].starts(with: "!--".utf8) {
                    skip(to: "-->")
                    continue
                }
                let closes = bytes[index] == UInt8(ascii: "/")
                if closes { index += 1 }
                let start = index
                while index < bytes.count, bytes[index] > UInt8(ascii: " "),
                      bytes[index] != UInt8(ascii: "/"), bytes[index] != UInt8(ascii: ">") { index += 1 }
                let name = String(decoding: bytes[start..<index], as: UTF8.self).lowercased()
                // A quoted value can contain tags.
                while index < bytes.count, bytes[index] != UInt8(ascii: ">") {
                    let isQuote = bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'")
                    index += 1
                    if isQuote, bytes[index - 2] == UInt8(ascii: "=") {
                        skip(to: bytes[index - 1] == UInt8(ascii: "'") ? "'" : "\"")
                        index += 1
                    }
                }
                if closes {
                    if open.last == name { open.removeLast() }
                } else if name == "script" || name == "style" {
                    skip(to: "</")
                } else if name.first?.isLetter == true, !unnestedTags.contains(name), bytes[index - 1] != UInt8(ascii: "/") {
                    open.append(name)
                }
            }
            return open.count > limit
        }
    }

    /// Tags without contents, and those that end where the next one begins. Pages often leave them open.
    private static let unnestedTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
        "p", "li", "dt", "dd", "thead", "tbody", "tfoot", "tr", "td", "th", "colgroup", "option", "optgroup"
    ]

    private struct HTMLStyle {
        var bold = false, italic = false, underline = false, strikethrough = false
        var monospaced = false, preformatted = false
        var scale: CGFloat = 1
        var link: URL?

        var attributes: [NSAttributedString.Key: Any] {
            let size = 12 * scale, weight: NSFont.Weight = bold ? .bold : .regular
            var font = monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
                : NSFont.systemFont(ofSize: size, weight: weight)
            if italic {
                let descriptor = font.fontDescriptor
                font = NSFont(descriptor: descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.italic)),
                              size: size) ?? font
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font]
            if underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if strikethrough { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link { attributes[.link] = link }
            return attributes
        }

        mutating func apply(css: String) {
            for declaration in css.lowercased().split(separator: ";") {
                let parts = declaration.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2 else { continue }
                let value = parts[1]
                switch parts[0] {
                case "font-weight": bold = value.hasPrefix("bold") || (Int(value) ?? 0) >= 600
                case "font-style": italic = value.hasPrefix("italic") || value.hasPrefix("oblique")
                case "text-decoration", "text-decoration-line":
                    underline = underline || value.contains("underline")
                    strikethrough = strikethrough || value.contains("line-through")
                case "white-space": preformatted = value.hasPrefix("pre")
                default: break
                }
            }
        }
    }

    private final class HTMLText {
        private static let skipped: Set<String> = [
            "head", "script", "style", "title", "meta", "link", "noscript", "template", "img", "svg", "object", "iframe"
        ]
        private static let blocks: Set<String> = [
            "p", "div", "section", "article", "header", "footer", "ul", "ol", "li", "table", "tr", "blockquote", "pre",
            "h1", "h2", "h3", "h4", "h5", "h6", "dl", "dt", "dd", "figure", "hr"
        ]
        private static let headingScales: [String: CGFloat] = ["h1": 1.6, "h2": 1.4, "h3": 1.2]

        private let limit: Int
        private let text = NSMutableAttributedString()
        private var endsLine = true, endsWithSpace = false

        init(limit: Int) { self.limit = limit }

        var result: NSAttributedString? {
            let string = text.string as NSString
            var length = min(limit, string.length)
            while length > 0, let scalar = Unicode.Scalar(string.character(at: length - 1)),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) { length -= 1 }
            guard length > 0 else { return nil }
            let range = string.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: length))
            return text.attributedSubstring(from: range)
        }

        private enum Step {
            case open(XMLNode, HTMLStyle), close(name: String, HTMLStyle)
        }

        /// Walks the nodes with a list of steps, since recursion would use up the small stack of a background thread.
        func append(_ node: XMLNode, style: HTMLStyle) {
            var steps = [Step.open(node, style)]
            while text.length < limit, let step = steps.popLast() {
                switch step {
                case .open(let node, let style): open(node, style: style, steps: &steps)
                case .close(let name, let style):
                    if name == "td" || name == "th" { add("\t", style: style, verbatim: true) }
                    if Self.blocks.contains(name) { breakLine() }
                }
            }
        }

        private func open(_ node: XMLNode, style: HTMLStyle, steps: inout [Step]) {
            if node.kind == .text {
                if let string = node.stringValue { add(string, style: style) }
                return
            }
            guard let element = node as? XMLElement, let name = element.name?.lowercased(),
                  !Self.skipped.contains(name) else { return }
            if name == "br" { return add("\n", style: style, verbatim: true) }
            var style = style
            switch name {
            case "b", "strong", "th": style.bold = true
            case "i", "em", "cite", "var": style.italic = true
            case "u", "ins": style.underline = true
            case "s", "strike", "del": style.strikethrough = true
            case "code", "kbd", "samp", "tt": style.monospaced = true
            case "pre": (style.monospaced, style.preformatted) = (true, true)
            case "h1", "h2", "h3", "h4", "h5", "h6": (style.bold, style.scale) = (true, Self.headingScales[name] ?? 1)
            case "a":
                if let href = element.attribute(forName: "href")?.stringValue, let url = URL(string: href),
                   ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { style.link = url }
            default: break
            }
            if let css = element.attribute(forName: "style")?.stringValue { style.apply(css: css) }
            if Self.blocks.contains(name) { breakLine() }
            if name == "li" { add("• ", style: style, verbatim: true) }
            steps.append(.close(name: name, style))
            for child in (element.children ?? []).reversed() { steps.append(.open(child, style)) }
        }

        private func breakLine() {
            guard !endsLine else { return }
            // A space before a line end is never shown.
            if endsWithSpace { text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1)) }
            text.append(NSAttributedString(string: "\n"))
            (endsLine, endsWithSpace) = (true, false)
        }

        private func add(_ string: String, style: HTMLStyle, verbatim: Bool = false) {
            var string = string
            if !verbatim && !style.preformatted {
                var collapsed = "", pendingSpace = false
                for character in string {
                    if character.isWhitespace { pendingSpace = true; continue }
                    if pendingSpace { collapsed.append(" ") }
                    pendingSpace = false
                    collapsed.append(character)
                }
                if pendingSpace { collapsed.append(" ") }
                if (endsLine || endsWithSpace), collapsed.hasPrefix(" ") { collapsed.removeFirst() }
                string = collapsed
            }
            guard let last = string.last else { return }
            text.append(NSAttributedString(string: string, attributes: style.attributes))
            (endsLine, endsWithSpace) = (last.isNewline, last.isWhitespace && !last.isNewline)
        }
    }

    /// Keeps fonts, underlines, strikethroughs and links. Source colours are dropped
    /// because they assume the copying app's background.
    static func sanitized(rtf: Data, limit: Int) -> NSAttributedString? {
        guard let source = NSAttributedString(rtf: rtf, documentAttributes: nil), source.length > 0 else { return nil }
        let range = (source.string as NSString).rangeOfComposedCharacterSequences(
            for: NSRange(location: 0, length: min(limit, source.length)))
        let text = NSMutableAttributedString(attributedString: source.attributedSubstring(from: range))
        let kept: Set<NSAttributedString.Key> = [.font, .underlineStyle, .strikethroughStyle, .link]
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            for key in attributes.keys where !kept.contains(key) { text.removeAttribute(key, range: range) }
        }
        return text
    }

    /// Fonts keep their family and traits, sized relative to a 12 pt body in the source.
    static func attributed(_ text: NSAttributedString, baseSize: CGFloat) -> AttributedString {
        var result = AttributedString()
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            var run = AttributedString((text.string as NSString).substring(with: range))
            if let font = attributes[.font] as? NSFont {
                let size = min(max(font.pointSize / 12, 0.75), 3) * baseSize
                run.font = Font(NSFont(descriptor: font.fontDescriptor, size: size) ?? font)
            }
            if let style = attributes[.underlineStyle] as? Int, style != 0 { run.underlineStyle = .single }
            if let style = attributes[.strikethroughStyle] as? Int, style != 0 { run.strikethroughStyle = .single }
            if let link = attributes[.link] as? URL { run.link = link }
            result += run
        }
        return result
    }
}
