import SwiftUI

struct FileColumns: View {
    let browser: FileBrowser
    let listing: FileListing
    let settings: NotchSettings
    let onFileDragEnded: () -> Void

    private var defaultColumnWidth: CGFloat { 164 + 8 * (settings.interfaceSize.panelText - FileDisplaySize.small.panelText) }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(listing.columns) { column in
                        let title = column.id.map(browser.name(for:)) ?? browser.title
                        ResizableFileColumn(title: title, defaultWidth: defaultColumnWidth,
                                            content: columnView(column).accessibilityLabel(title))
                            .id(column.id.map(FileBrowser.Destination.folder) ?? browser.destination)
                    }
                }
                .frame(maxHeight: .infinity)
            }
            // Leave room for the panel's outer resize handle when scrolled to the last column.
            .padding(.trailing, 8)
            .onChange(of: browser.columnPath.last, initial: true) { _, folder in
                scroll.scrollTo(folder.map(FileBrowser.Destination.folder) ?? browser.destination, anchor: folder == nil ? .leading : .trailing)
            }
        }
    }

    private func columnView(_ column: FileListing.Column) -> some View {
        let selection = Binding(
            get: { column.selected(from: browser.selection) },
            set: { browser.selectColumnItems($0, in: column.id) }
        )
        // SwiftUI walks every row of the column when the values this row builder holds change. Holding the
        // column or this view would change them on every click, so it holds only what a row needs.
        let folder = column.id
        let revealedFolder = column.revealedFolder
        let browser = browser
        let settings = settings
        let onFileDragEnded = onFileDragEnded
        return List(selection: selection) {
            ForEach(column.entries) { entry in
                FileColumnRow(entry: entry, column: folder, browser: browser, settings: settings,
                              onFileDragEnded: onFileDragEnded)
                    .tag(entry.id)
                    .itemProvider { NSItemProvider(object: entry.url as NSURL) }
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                    .listRowBackground(Color.accentColor.opacity(revealedFolder == entry.id ? 0.13 : 0))
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ColumnClickTarget { browser.selectColumnItems([], in: column.id) })
        .contextMenu(forSelectionType: URL.self) { items in
            FileCommands(browser: browser, items: items, cleanupInstaller: settings.cleansDiskImageAfterInstall)
        } primaryAction: { items in
            if NotchPanel.current?.shouldIgnorePrimaryAction(for: items) == true { return }
            browser.openItems(items)
        }
        .overlay {
            if column.id != nil && column.entries.isEmpty {
                if column.isLoading {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(L10n.text("載入中…"))
                } else {
                    Text(L10n.text("沒有項目"))
                        .font(settings.panelFont(size: settings.interfaceSize.panelText))
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

/// One row of a column. The list compares every row with its last value whenever the column changes,
/// so a row holds its own entry and never the column's. Its body stays a single view, which lets the
/// list build rows only as they scroll into view.
private struct FileColumnRow: View {
    let entry: FileEntry
    let column: URL?
    let browser: FileBrowser
    let settings: NotchSettings
    let onFileDragEnded: () -> Void

    var body: some View {
        let size = settings.interfaceSize
        HStack(spacing: 6) {
            BrowserFileIcon(entry: entry, side: size.row.icon, loadsFileIcon: browser.fileIconsEnabled)
            Text(entry.name)
                .font(settings.panelFont(size: size.panelText))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(browser.tooltip(for: entry))
            Spacer(minLength: 0)
            if !entry.tags.isEmpty {
                FileTagDots(tags: entry.tags, size: max(8, size.panelText - 4))
            }
            if entry.canExpand {
                Image(systemName: "chevron.forward")
                    .font(.system(size: max(8, size.panelIcon - 5), weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: size.row.height)
        .overlay {
            if entry.canExpand { FileDropRegion(scope: .item(.folder(entry.url)), browser: browser) }
        }
        .background(FileDragSource(entry: entry, browser: browser, scope: .column(column), didEnd: onFileDragEnded,
                                   selectOnPress: { browser.selectColumnItems([entry.id], in: column) }))
    }
}

private struct ResizableFileColumn<Content: View>: View {
    let title: String
    let defaultWidth: CGFloat
    let content: Content

    @State private var widthOverride: CGFloat?
    @GestureState private var dragOffset: CGFloat = 0

    private var baseWidth: CGFloat { widthOverride ?? defaultWidth }
    private var width: CGFloat { clampedWidth(baseWidth + dragOffset) }

    var body: some View {
        HStack(spacing: 0) {
            content.frame(width: width)

            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
                .frame(width: 7)
                .contentShape(.rect)
                .columnResizePointer()
                .gesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .global)
                        .updating($dragOffset) { drag, offset, _ in offset = drag.translation.width }
                        .onEnded { drag in widthOverride = clampedWidth(baseWidth + drag.translation.width) }
                )
                .accessibilityElement()
                .accessibilityLabel(L10n.text("「%@」欄寬", title))
                .accessibilityValue(L10n.text("%@ 點", String(Int(width.rounded()))))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: widthOverride = clampedWidth(width + 10)
                    case .decrement: widthOverride = clampedWidth(width - 10)
                    @unknown default: break
                    }
                }
        }
    }

    private func clampedWidth(_ width: CGFloat) -> CGFloat {
        min(480, max(112, width))
    }
}

struct ColumnClickTarget: NSViewRepresentable {
    let clearSelection: () -> Void

    func makeNSView(context: Context) -> Target { Target() }

    func updateNSView(_ view: Target, context: Context) {
        view.clearSelection = clearSelection
    }

    final class Target: NSView {
        var clearSelection: () -> Void = {}

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
