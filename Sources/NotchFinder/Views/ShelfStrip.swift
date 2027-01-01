import AppKit
import SwiftUI

/// A row of collected files above the current view. Drag one item, or the stack to take everything.
struct ShelfStrip: View {
    let shelf: FileShelf
    let tabs: BrowserTabs
    let settings: NotchSettings
    let onFileDragMoved: (NSPoint) -> Void
    let onFileDragEnded: () -> Void

    private var iconSide: CGFloat { settings.interfaceSize.row.icon + 8 }
    private var textSize: CGFloat { max(10, settings.interfaceSize.panelText - 2) }
    private var height: CGFloat { iconSide + textSize + 32 }

    var body: some View {
        HStack(spacing: 4) {
            if shelf.items.isEmpty {
                emptyMessage
            } else {
                if shelf.hasMultipleAvailableItems {
                    stack
                    Divider().padding(.vertical, 10)
                }
                collection
                Button(L10n.text("清空"), action: shelf.removeAll)
                    .controlSize(.small)
                    .help(L10n.text("清空暫存架"))
                    .accessibilityLabel(L10n.text("清空暫存架"))
            }
        }
        .font(settings.panelFont(size: textSize))
        .padding(.horizontal, 12)
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .background(Color.accentColor.opacity(shelf.isDropTarget ? 0.16 : 0))
        // Quick Look should keep opening from the file's icon in the folder.
        .environment(\.quickLookSources, nil)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("暫存架"))
    }

    private var emptyMessage: some View {
        Label(L10n.text("把檔案拖到這裡，收集後再一起拖出"), systemImage: "tray.and.arrow.down")
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(shelf.isDropTarget ? Color.accentColor : Color.secondary.opacity(0.4),
                                  style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
            .padding(.vertical, 6)
    }

    private var stack: some View {
        let available = shelf.items.filter(\.isAvailable)
        let title = L10n.text("全部（%@）", available.count.formatted(.number.locale(L10n.locale)))
        return ShelfTile(title: title, width: iconSide + 34) {
            ZStack {
                ForEach(Array(available.prefix(3).enumerated().reversed()), id: \.element.id) { index, item in
                    icon(item.entry)
                        .scaleEffect(1 - CGFloat(index) * 0.12)
                        .offset(x: CGFloat(index) * 6)
                }
            }
        }
        .help(L10n.text("拖曳這裡，一次拖出全部項目"))
        .background { dragSource(available[0].entry, ids: Set(available.map(\.id))) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(L10n.text("拖曳這裡，一次拖出全部項目"))
    }

    private var collection: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 2) {
                    ForEach(shelf.items) { item in
                        tile(item).id(item.id)
                    }
                }
            }
            .scrollIndicators(.never)
            .onChange(of: shelf.items.last?.id) { _, last in
                if let last { scroll.scrollTo(last) }
            }
        }
    }

    private func tile(_ item: FileShelf.Item) -> some View {
        let remove = { shelf.remove([item.id]) }
        return ShelfTile(title: item.entry.name, width: iconSide + 44, remove: remove) { icon(item.entry) }
            .opacity(item.isAvailable ? 1 : 0.4)
            .help(item.isAvailable ? item.url.path : L10n.text("找不到「%@」", item.entry.name))
            .background {
                if item.isAvailable { dragSource(item.entry, ids: [item.id]) }
            }
            .onTapGesture(count: 2) { open(item) }
            .contextMenu {
                if item.isAvailable {
                    Button(L10n.text("開啟")) { open(item) }
                    Button(L10n.text("在 Finder 中顯示")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                    Divider()
                }
                Button(L10n.text("從暫存架移除"), action: remove)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.isAvailable ? item.entry.name : L10n.text("找不到「%@」", item.entry.name))
            .accessibilityActions {
                if item.isAvailable { Button(L10n.text("開啟")) { open(item) } }
                Button(L10n.text("從暫存架移除"), action: remove)
            }
    }

    private func icon(_ entry: FileEntry) -> some View {
        BrowserFileIcon(entry: entry, side: iconSide, loadsFileIcon: tabs.active.browser.fileIconsEnabled)
    }

    private func dragSource(_ entry: FileEntry, ids: Set<FileShelf.Item.ID>) -> some View {
        ShelfDragSource(entry: entry, files: { shelf.beginDrag(ids) }, didMove: onFileDragMoved) { operation in
            shelf.endDrag(operation, isUpdatingFiles: tabs.active.browser.isUpdatingFiles)
            onFileDragEnded()
        }
    }

    private func open(_ item: FileShelf.Item) {
        guard item.isAvailable else { return }
        if item.entry.isFolder { tabs.navigate(to: item.url) }
        else { NSWorkspace.shared.open(item.url) }
    }
}

private struct ShelfTile<Icon: View>: View {
    let title: String
    let width: CGFloat
    var remove: (() -> Void)?
    @ViewBuilder let icon: Icon
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 4) {
            icon
            Text(title).lineLimit(1).truncationMode(.middle)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
        .frame(width: width)
        .background(.primary.opacity(isHovered ? 0.07 : 0), in: .rect(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if let remove, isHovered {
                Button(L10n.text("從暫存架移除"), systemImage: "xmark.circle.fill", action: remove)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 14))
                    .help(L10n.text("從暫存架移除"))
                    .padding(3)
            }
        }
        .contentShape(.rect)
        .onHover { isHovered = $0 }
    }
}

private struct ShelfDragSource: NSViewRepresentable {
    let entry: FileEntry
    let files: () -> [URL]
    let didMove: (NSPoint) -> Void
    let didEnd: (NSDragOperation) -> Void

    func makeNSView(context: Context) -> FileDragTarget {
        let view = FileDragTarget()
        view.isShelfItem = true
        return view
    }

    func updateNSView(_ view: FileDragTarget, context: Context) {
        view.entry = entry
        view.files = files
        view.didMove = didMove
        view.didDrag = didEnd
    }
}

/// Covers the top of the panel so files can be dropped as soon as it opens under the notch.
struct ShelfDropRegion: NSViewRepresentable {
    let shelf: FileShelf

    func makeNSView(context: Context) -> Receiver {
        let view = Receiver()
        view.registerForDraggedTypes([.fileURL])
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: Receiver, context: Context) {
        view.shelf = shelf
    }

    final class Receiver: NSView {
        weak var shelf: FileShelf?
        private var operation: NSDragOperation = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let urls = FileDropRegion.urls(from: sender.draggingPasteboard) ?? []
            operation = shelf?.canAdd(urls) == true
                ? FileDropRegion.referenceOperation(allowed: sender.draggingSourceOperationMask) : []
            setTargeted(!operation.isEmpty)
            return operation
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { operation }
        override func draggingExited(_ sender: (any NSDraggingInfo)?) { setTargeted(false) }
        override func draggingEnded(_ sender: any NSDraggingInfo) { setTargeted(false) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { setTargeted(false) }
        }

        private func setTargeted(_ targeted: Bool) {
            shelf?.setDropTarget(targeted, region: ObjectIdentifier(self))
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            setTargeted(false)
            guard let urls = FileDropRegion.urls(from: sender.draggingPasteboard) else { return false }
            return shelf?.add(urls) != nil
        }
    }
}
