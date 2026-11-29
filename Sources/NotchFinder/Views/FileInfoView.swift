import AppKit
import SwiftUI

struct FileInfoView: View {
    let request: FileBrowser.InfoRequest
    let browser: FileBrowser
    let settings: NotchSettings
    @Environment(\.displayScale) private var displayScale
    @State private var metadata: Metadata?
    @State private var headerIcon: NSImage?
    @State private var calculatedSize: SizeCalculation?
    @State private var isLocked = false
    @State private var lockError: String?
    @State private var tagRefreshRevision = 0
    @State private var newTagName = ""
    @State private var newTagColor: FinderTagColor = .red

    private var textSize: CGFloat { settings.interfaceSize.panelText }
    private var urls: [URL] { request.urls }

    var body: some View {
        let _ = tagRefreshRevision
        let _ = browser.isUpdatingFiles
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    detailsGrid
                    if urls.count == 1, metadata?.canToggleLock == true, !browser.showsTrash {
                        Toggle(L10n.text("已鎖定"), isOn: Binding(get: { isLocked }, set: setLocked))
                            .font(settings.panelFont(size: textSize))
                    }
                    if let lockError {
                        Text(lockError)
                            .font(settings.panelFont(size: textSize - 1))
                            .foregroundStyle(.red)
                    }
                    if !browser.showsTrash {
                        tagsSection
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 310)
            Divider()
            HStack {
                Button(L10n.text("在 Finder 中顯示")) {
                    NSWorkspace.shared.activateFileViewerSelecting(urls)
                }
                Button(L10n.text("複製路徑")) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    _ = pasteboard.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
                }
                Spacer()
                Button(L10n.text("完成"), action: browser.dismissInfo)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .font(settings.panelFont(size: textSize))
        .padding(16)
        .frame(width: 376)
        .background {
            Button("", action: browser.dismissInfo)
                .keyboardShortcut(.cancelAction)
                .hidden()
        }
        .task(id: request.id) {
            await loadMetadataAndSize()
        }
        .task(id: "\(request.id.uuidString):\(tagRefreshRevision)") {
            guard urls.count == 1, let first = urls.first else {
                headerIcon = nil
                return
            }
            let loaded = await FileIconCache.loadIcon(
                forURL: first,
                fallbackColors: browser.sidebar.tagColorsByName,
                scale: displayScale
            )
            if !Task.isCancelled { headerIcon = loaded }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            iconView
                .frame(width: 48, height: 48)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(metadata?.title ?? fallbackTitle)
                    .font(settings.panelFont(size: textSize + 2, weight: .semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Text(sizeSummaryText)
                    .font(settings.panelFont(size: textSize - 1))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var iconView: some View {
        if urls.count == 1, let first = urls.first {
            let icon = headerIcon ?? FileIconCache.synchronousIcon(for: first, fallbackColors: browser.sidebar.tagColorsByName)
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 34))
                .foregroundStyle(Color.accentColor)
        }
    }

    private var detailsGrid: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 7) {
            if let kind = metadata?.kind {
                row(L10n.text("種類"), kind)
            }
            row(L10n.text("大小"), detailedSizeText)
            if let location = metadata?.locationPath, !location.isEmpty {
                row(L10n.text("位置"), location, selectable: true)
            }
            if let originalPath = metadata?.originalPath {
                row(L10n.text("原始位置"), originalPath, selectable: true)
            }
            if let created = metadata?.created {
                row(L10n.text("建立日期"), formattedDate(created))
            }
            if let modified = metadata?.modified {
                row(L10n.text("修改日期"), formattedDate(modified))
            }
        }
        .font(settings.panelFont(size: textSize - 1))
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.045), in: .rect(cornerRadius: 8))
    }

    private var tagsSection: some View {
        let fallbackColors = browser.sidebar.tagColorsByName
        let tagState = LocalFileOperations.tags(for: urls, fallbackColors: fallbackColors)
        var seen: Set<String> = []
        let menuTags = (browser.sidebar.allTags + tagState.ordered).filter { seen.insert($0.name).inserted }.map { tag in
            FileTag(name: tag.name, color: fallbackColors[tag.name] ?? tag.color)
        }
        let targets = request.urls

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.text("標籤"))
                    .font(settings.panelFont(size: textSize - 1, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !menuTags.isEmpty {
                    tagActionMenu(menuTags: menuTags, tagState: tagState, fallbackColors: fallbackColors, targets: targets)
                }
            }

            if tagState.ordered.isEmpty {
                Text(L10n.text("沒有標籤"))
                    .font(settings.panelFont(size: textSize - 1))
                    .foregroundStyle(.secondary)
            } else {
                appliedTagChips(tags: tagState.ordered, fallbackColors: fallbackColors, targets: targets)
            }

            newTagInputRow
        }
    }

    private func tagActionMenu(
        menuTags: [FileTag],
        tagState: (common: Set<String>, any: Set<String>, ordered: [FileTag]),
        fallbackColors: [String: FinderTagColor],
        targets: [URL]
    ) -> some View {
        Menu(L10n.text("設定標籤")) {
            ForEach(menuTags) { tag in
                Button {
                    applyTagChange {
                        try LocalFileOperations.toggleTag(tag, on: targets, fallbackColors: fallbackColors)
                    }
                } label: {
                    let mark: TagSelectionMark = if tagState.common.contains(tag.name) {
                        .selected
                    } else if tagState.any.contains(tag.name) {
                        .partial
                    } else {
                        .none
                    }
                    TagMenuLabel(name: tag.name, color: tag.color, mark: mark)
                }
            }
            if !tagState.any.isEmpty {
                Divider()
                Button(L10n.text("清除標籤"), role: .destructive) {
                    applyTagChange { try LocalFileOperations.clearTags(on: targets) }
                }
            }
        }
        .controlSize(.small)
        .disabled(browser.isUpdatingFiles)
    }

    private func appliedTagChips(
        tags: [FileTag],
        fallbackColors: [String: FinderTagColor],
        targets: [URL]
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(tags) { tag in
                    let resolvedColor = fallbackColors[tag.name] ?? tag.color
                    HStack(spacing: 5) {
                        TagColorDot(color: resolvedColor, size: max(8, textSize - 4))
                        Text(tag.name)
                            .font(settings.panelFont(size: textSize - 1))
                        Button {
                            applyTagChange {
                                try LocalFileOperations.removeTag(named: tag.name, from: targets, fallbackColors: fallbackColors)
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: max(8, textSize - 5), weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.text("移除標籤"))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.primary.opacity(0.07), in: Capsule())
                }
            }
        }
    }

    private var newTagInputRow: some View {
        HStack(spacing: 6) {
            Menu {
                TagColorMenuButtons(selected: newTagColor) { option in
                    newTagColor = option
                }
            } label: {
                TagColorDot(color: newTagColor, size: max(11, textSize - 1))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(L10n.text("標籤顏色"))

            TextField(L10n.text("新增標籤…"), text: $newTagName)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .onSubmit(createAndApplyTag)

            Button(L10n.text("新增"), action: createAndApplyTag)
                .controlSize(.small)
                .disabled(newTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || browser.isUpdatingFiles)
        }
    }

    private func createAndApplyTag() {
        lockError = nil
        do {
            let tag = try browser.sidebar.upsertTag(named: newTagName, color: newTagColor)
            newTagName = ""
            let targets = request.urls
            let fallbackColors = browser.sidebar.tagColorsByName
            applyTagChange {
                try LocalFileOperations.addTag(tag, to: targets, fallbackColors: fallbackColors)
            }
        } catch {
            lockError = error.localizedDescription
        }
    }

    private func row(_ label: String, _ value: String, selectable: Bool = false) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            Group {
                if selectable {
                    Text(value).textSelection(.enabled)
                } else {
                    Text(value)
                }
            }
            .lineLimit(2)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var fallbackTitle: String {
        if urls.count == 1, let first = urls.first {
            return first.path == "/" ? L10n.text("根目錄") : first.lastPathComponent
        }
        return L10n.text("%@ 個項目", urls.count.formatted(.number.locale(L10n.locale)))
    }

    private var sizeSummaryText: String {
        if let calculatedSize {
            let formatted = calculatedSize.bytes.formatted(.byteCount(style: .file).locale(L10n.locale))
            return calculatedSize.isComplete ? formatted : L10n.text("正在計算大小…")
        }
        if let bytes = metadata?.directBytes {
            return bytes.formatted(.byteCount(style: .file).locale(L10n.locale))
        }
        return L10n.text("正在計算大小…")
    }

    private var detailedSizeText: String {
        let locale = L10n.locale
        if let calculatedSize {
            if !calculatedSize.isComplete { return L10n.text("正在計算大小…") }
            let formatted = calculatedSize.bytes.formatted(.byteCount(style: .file).locale(locale))
            if metadata?.isFolder == true || urls.count > 1 {
                let countText = L10n.text("%@ 個項目", calculatedSize.itemCount.formatted(.number.locale(locale)))
                return "\(formatted)（\(countText)）"
            }
            let exact = calculatedSize.bytes.formatted(.number.locale(locale))
            return "\(formatted)（\(exact) B）"
        }
        if let bytes = metadata?.directBytes {
            let formatted = bytes.formatted(.byteCount(style: .file).locale(locale))
            let exact = bytes.formatted(.number.locale(locale))
            return "\(formatted)（\(exact) B）"
        }
        return L10n.text("正在計算大小…")
    }

    private func formattedDate(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.locale))
    }

    private func setLocked(_ value: Bool) {
        guard urls.count == 1, let target = urls.first else { return }
        lockError = nil
        do {
            var resourceValues = URLResourceValues()
            resourceValues.isUserImmutable = value
            var mutableTarget = target
            try mutableTarget.setResourceValues(resourceValues)
            isLocked = value
            browser.reload()
        } catch {
            lockError = error.localizedDescription
        }
    }

    private func applyTagChange(_ change: @escaping @Sendable () throws -> [FileReversal]) {
        guard !urls.isEmpty else { return }
        Task {
            let urls = self.urls
            do {
                _ = try await Task.detached(priority: .userInitiated) { try change() }.value
                tagRefreshRevision &+= 1
                if !(urls.count == 1 && urls.first == browser.directory) {
                    browser.reload()
                }
            } catch {
                lockError = error.localizedDescription
            }
        }
    }

    private func loadMetadataAndSize() async {
        let targets = urls
        let showsTrash = browser.showsTrash
        let loaded = await Task.detached(priority: .userInitiated) {
            Self.readMetadata(for: targets, includeOriginalPath: showsTrash)
        }.value
        guard !Task.isCancelled else { return }
        metadata = loaded
        isLocked = loaded.isLocked
        if let bytes = loaded.directBytes {
            calculatedSize = SizeCalculation(bytes: bytes, itemCount: 1, isComplete: true)
            return
        }
        calculatedSize = SizeCalculation(bytes: 0, itemCount: 0, isComplete: false)
        let sizeTask = Task.detached(priority: .utility) {
            Self.computeTotalSize(of: targets)
        }
        let result = await withTaskCancellationHandler {
            await sizeTask.value
        } onCancel: {
            sizeTask.cancel()
        }
        guard !Task.isCancelled else { return }
        calculatedSize = result
    }
}
