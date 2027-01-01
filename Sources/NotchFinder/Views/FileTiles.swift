import AppKit
import SwiftUI

struct FileTiles: View {
    enum Layout { case grid, filmstrip }

    let browser: FileBrowser
    let entries: [FileEntry]
    let settings: NotchSettings
    let layout: Layout
    let releaseSearchFocus: () -> Void
    var onFileDragEnded: () -> Void = {}
    @State private var anchor: URL?

    private var interfaceSize: FileDisplaySize { settings.interfaceSize }
    private var filmstripSide: CGFloat { interfaceSize.row.icon + 16 }

    var body: some View {
        switch layout {
        case .grid: grid
        case .filmstrip: filmstrip
        }
    }

    private var grid: some View {
        let base = interfaceSize.grid
        let iconSide = CGFloat(settings.gridIconSize)
        let tileWidth = base.width + (iconSide - base.icon)
        let tileHeight = base.height + (iconSide - base.icon)
        return GeometryReader { viewport in
            // Mirrors how the adaptive grid below fits its columns.
            let columns = max(1, Int((viewport.size.width - 20 + 8) / (tileWidth + 8)))
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: tileWidth), spacing: 8)], spacing: 9) {
                        ForEach(entries) { entry in
                            tile(entry, side: iconSide, nameLines: 2)
                                .frame(maxWidth: .infinity)
                                .frame(height: tileHeight)
                                .id(entry.id)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .top)
                    .background {
                        Color.clear
                            .contentShape(.rect)
                            .onTapGesture {
                                browser.selectItems([])
                                anchor = nil
                            }
                    }
                }
                .onChange(of: columns, initial: true) { _, count in browser.iconGridColumns = count }
                .onChange(of: browser.selectionRevealGeneration) {
                    if let item = entries.first(where: { browser.selection.contains($0.id) })?.id { scroll.scrollTo(item) }
                }
            }
        }
    }

    private var filmstrip: some View {
        let selected = entries.first { browser.selection.contains($0.id) }?.id
        return ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 4) {
                    ForEach(entries) { entry in
                        tile(entry, side: filmstripSide, nameLines: 1)
                            .frame(width: filmstripSide + 44)
                            .id(entry.id)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .frame(height: filmstripSide + interfaceSize.panelText + 32)
            .onChange(of: selected, initial: true) { _, item in
                if let item { scroll.scrollTo(item, anchor: .center) }
            }
        }
    }

    private func tile(_ entry: FileEntry, side: CGFloat, nameLines: Int) -> some View {
        let selected = browser.selection.contains(entry.id)
        return Button { select(entry.id) } label: {
            VStack(spacing: 6) {
                if layout == .filmstrip && !entry.isFolder && !entry.supportsMediaThumbnail {
                    GalleryThumbnail(entry: entry, side: side, loadsFileIcon: browser.fileIconsEnabled)
                } else {
                    BrowserFileIcon(entry: entry, side: side, loadsFileIcon: browser.fileIconsEnabled)
                }
                HStack(spacing: 4) {
                    if !entry.tags.isEmpty {
                        FileTagDots(tags: entry.tags, size: max(7, interfaceSize.panelText - 4))
                    }
                    Text(entry.name)
                        .font(settings.panelFont(size: interfaceSize.panelText))
                        .multilineTextAlignment(.center)
                        .truncationMode(.middle)
                        .lineLimit(nameLines)
                }
            }
            .padding(4)
        }
        .buttonStyle(PanelButtonStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: L10n.text("開啟")) { browser.openItems([entry.id]) }
        .contextMenu {
            FileCommands(browser: browser, items: selected ? browser.selection : [entry.id],
                         cleanupInstaller: settings.cleansDiskImageAfterInstall)
        }
        .help(browser.tooltip(for: entry))
        .folderDrop(entry.canExpand ? entry.url : nil, browser: browser)
        .background(FileDragSource(entry: entry, browser: browser,
                                   allowsMovingSelection: true, didEnd: onFileDragEnded,
                                   selectOnPress: { select(entry.id) }))
    }

    private func select(_ item: URL) {
        releaseSearchFocus()
        let selection = Self.selection(clicking: item, modifiers: NSEvent.modifierFlags, in: entries,
                                       current: browser.selection, anchor: &anchor)
        browser.selectItems(selection)
    }

    /// The selection after a click. Shift extends it from `anchor`, which every click keeps up to date.
    static func selection(clicking item: URL, modifiers: NSEvent.ModifierFlags, in entries: [FileEntry],
                          current: Set<URL>, anchor: inout URL?) -> Set<URL> {
        if modifiers.contains(.shift) {
            // The arrow keys and returning to an enclosing folder select an item without a click.
            if current.count == 1, let only = current.first { anchor = only }
            if let start = anchor,
               let first = entries.firstIndex(where: { $0.id == start }),
               let last = entries.firstIndex(where: { $0.id == item }) {
                let range = Set(entries[min(first, last)...max(first, last)].map(\.id))
                return modifiers.contains(.command) ? current.union(range) : range
            }
        }
        anchor = item
        return modifiers.contains(.command) ? current.symmetricDifference([item]) : [item]
    }
}

private struct GalleryThumbnail: View {
    let entry: FileEntry
    let side: CGFloat
    let loadsFileIcon: Bool
    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: NSImage?

    var body: some View {
        BrowserFileIcon(entry: entry, side: side, loadsFileIcon: loadsFileIcon, thumbnail: thumbnail)
            .task(id: entry) {
                thumbnail = nil
                thumbnail = await FileIconCache.quickLookThumbnail(at: entry.url, side: side, scale: displayScale, iconMode: true)
            }
    }
}
