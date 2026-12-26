import AppKit
import SwiftUI

struct BrowserSidebar: View {
    private static let ejectSymbol = "eject.fill"
    private let toolbarSpacing: CGFloat = 4
    private let toolbarInset: CGFloat = 8
    private let rowSpacing: CGFloat = 2

    let tabs: BrowserTabs
    @Bindable var settings: NotchSettings
    let preset: PanelStylePreset
    let toolbarHeight: CGFloat
    let toolbarButtonSide: CGFloat
    let panelIconSize: CGFloat
    let panelTextSize: CGFloat
    let close: () -> Void
    let openSettings: () -> Void
    let confirmEmptyTrash: () -> Void
    let releaseSearchFocus: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var dropIndex: Int?
    @State private var fileDropFavorite: URL?
    @State private var hoveredEjectVolume: BrowserLocation.ID?
    @State private var ejectError: (title: String, message: String)?

    private var browser: FileBrowser { tabs.active.browser }
    private var iconSize: CGFloat { panelIconSize + 2 }
    private var rowHeight: CGFloat { max(27, panelIconSize + 11, panelTextSize + 12) }
    private var favoriteInsertionEdge: CGFloat { (rowHeight / 4).rounded() }

    private func dropDestination(for location: BrowserLocation, in locations: SidebarLocations) -> FileBrowser.DropDestination {
        location.url == locations.trashDirectory ? .trash : .folder(location.url)
    }

    var body: some View {
        VStack(spacing: 0) {
            PanelGlassToolbar {
                HStack(spacing: toolbarSpacing) {
                    PanelToolbarButton(title: L10n.text("收合"), symbol: "xmark",
                                       side: toolbarButtonSide, symbolSize: panelIconSize, action: close)
                    Spacer(minLength: 0)
                    PanelToolbarButton(
                        title: settings.panelPinned ? L10n.text("解除固定面板") : L10n.text("固定面板"),
                        symbol: settings.panelPinned ? "pin.fill" : "pin",
                        selected: settings.panelPinned,
                        side: toolbarButtonSide,
                        symbolSize: panelIconSize
                    ) {
                        settings.panelPinned.toggle()
                    }
                    PanelToolbarButton(title: L10n.text("設定…"), symbol: "gearshape",
                                       side: toolbarButtonSide, symbolSize: panelIconSize, action: openSettings)
                }
                .padding(.horizontal, toolbarInset)
                .frame(height: toolbarHeight)
            }
            .overlay { ShelfDropRegion(shelf: tabs.shelf) }

            locationsList

            if settings.showsClipboardInSidebar {
                let selected = tabs.showsClipboard
                Button {
                    releaseSearchFocus()
                    tabs.showClipboard()
                } label: {
                    label(L10n.text("剪貼簿"), symbol: "clipboard", selected: selected)
                }
                .buttonStyle(PanelButtonStyle(selected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
            }

            appearanceMenu
        }
        .background(preset.windowColor.opacity(colorScheme == .dark ? 0.74 : 0.83))
        .alert(ejectError?.title ?? "", isPresented: Binding(
            get: { ejectError != nil },
            set: { if !$0 { ejectError = nil } }
        ), presenting: ejectError) { _ in } message: { error in
            Text(error.message)
        }
    }

    private var appearanceMenu: some View {
        Menu {
            ForEach(PanelTheme.allCases, id: \.self) { option in
                Button {
                    settings.selectColorMode(option)
                } label: {
                    if settings.appearance.colorMode == option {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            Label {
                Text(settings.appearance.colorMode.label)
                    .font(settings.panelFont(size: panelTextSize))
            } icon: {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: panelIconSize))
            }
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel(L10n.text("外觀"))
        .accessibilityValue(settings.appearance.colorMode.label)
        .help(L10n.text("切換面板外觀"))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 13)
        .frame(height: PanelFooterStyle.rowHeight)
        .padding(.bottom, PanelFooterStyle.bottomPadding)
    }

    private var locationsList: some View {
        let locations = browser.sidebar
        let favorites = locations.visibleFavorites
        let places = locations.visibleLocations
        let tags = locations.visibleTagItems
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if locations.showsRecents {
                    let selected = browser.showsRecentItems && !tabs.showsClipboard
                    Button(action: tabs.showRecentItems) {
                        label(L10n.text("最近項目"), symbol: "clock", selected: selected)
                    }
                    .buttonStyle(PanelButtonStyle(selected: selected))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }

                VStack(alignment: .leading, spacing: 3) {
                    heading(L10n.text("喜好項目"))
                    VStack(alignment: .leading, spacing: rowSpacing) {
                        if favorites.isEmpty {
                            Text(L10n.text("將資料夾拖到這裡"))
                                .font(settings.panelFont(size: panelTextSize))
                                .foregroundStyle(.secondary)
                                .padding(9)
                        }
                        ForEach(favorites) { location in
                            locationRow(location)
                                .background {
                                    if fileDropFavorite == location.url {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.accentColor.opacity(0.22))
                                    }
                                }
                                // Only the row's middle moves files into the folder, as in Finder;
                                // its top and bottom edges still insert new favorites between rows.
                                // The highlight still covers the whole row, like a selection.
                                .overlay(FileDropRegion(scope: .item(dropDestination(for: location, in: locations)),
                                                        browser: browser) { targeted in
                                    if targeted { fileDropFavorite = location.url }
                                    else if fileDropFavorite == location.url { fileDropFavorite = nil }
                                }
                                .padding(.vertical, favoriteInsertionEdge))
                                .onDrag { SidebarFolderDrop.provider(for: location.url) }
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .topLeading)
                    .contentShape(.rect)
                    .overlay(alignment: .top) {
                        if let index = dropIndex {
                            Rectangle()
                                .fill(Color(nsColor: .secondaryLabelColor))
                                .frame(height: 1)
                                .offset(y: CGFloat(index) * (rowHeight + rowSpacing))
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }
                    }
                    .onDrop(of: SidebarFolderDrop.types, delegate: SidebarFolderDrop(
                        sidebar: locations, visibleItems: favorites,
                        rowHeight: rowHeight, rowSpacing: rowSpacing, insertionIndex: $dropIndex
                    ))
                }

                if !places.isEmpty {
                    VStack(alignment: .leading, spacing: rowSpacing) {
                        heading(L10n.text("位置"))
                        ForEach(places) { location in
                            locationRow(location, canEject: locations.canEject(location))
                                .fileDrop(dropDestination(for: location, in: locations), browser: browser)
                        }
                    }
                }

                if locations.showsTags {
                    VStack(alignment: .leading, spacing: rowSpacing) {
                        HStack(spacing: 4) {
                            heading(L10n.text("標籤"))
                            Spacer(minLength: 0)
                            Button {
                                tabs.beginEditing(.createTag([]))
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: max(10, panelIconSize - 4), weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20, height: 20)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .help(L10n.text("新增標籤…"))
                            .accessibilityLabel(L10n.text("新增標籤…"))
                            .padding(.trailing, 6)
                        }
                        ForEach(tags) { tag in
                            tagRow(tag)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
        }
        .frame(maxHeight: .infinity)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(settings.panelFont(size: panelTextSize - 1, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 9)
            .accessibilityAddTraits(.isHeader)
    }

    private func tagRow(_ tag: FileTag) -> some View {
        let locations = browser.sidebar
        let selected = !tabs.showsClipboard && browser.destination == .tag(tag.name)
        return Button {
            tabs.showTag(tag.name)
        } label: {
            HStack(spacing: 5) {
                TagColorDot(color: tag.color, size: max(10, iconSize - 5))
                    .frame(width: iconSize + 3)
                Text(tag.name)
                    .font(settings.panelFont(size: panelTextSize, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: rowHeight)
            .padding(.horizontal, 9)
        }
        .buttonStyle(PanelButtonStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .fileDrop(.tag(tag.name), browser: browser)
        .contextMenu {
            Button(L10n.text("新增標籤…")) {
                tabs.beginEditing(.createTag([]))
            }
            .disabled(browser.isUpdatingFiles)

            Button(L10n.text("重新命名標籤…")) {
                tabs.beginEditing(.renameTag(tag.name))
            }
            .disabled(browser.isUpdatingFiles)

            Menu(L10n.text("標籤顏色")) {
                TagColorMenuButtons(selected: tag.color) { option in
                    browser.setSidebarTagColor(option, for: tag.name)
                }
            }
            .disabled(browser.isUpdatingFiles)

            Divider()

            Button(L10n.text("從側邊欄隱藏")) {
                locations.setTagVisible(false, for: tag.name)
            }

            Button(L10n.text("刪除標籤…"), role: .destructive) {
                browser.deleteSidebarTag(tag.name)
            }
            .disabled(browser.isUpdatingFiles)
        }
    }

    private func locationRow(_ location: BrowserLocation, canEject: Bool = false) -> some View {
        let sidebar = browser.sidebar
        let selected = !tabs.showsClipboard && browser.destination == .folder(location.url)
        return Button {
            tabs.navigate(to: location.url)
        } label: {
            label(location.name, selected: selected) {
                SidebarLocationIcon(location: location, size: iconSize)
            }
            .padding(.trailing, canEject ? rowHeight : 0)
        }
        .buttonStyle(PanelButtonStyle(selected: selected, highlightsOnHover: hoveredEjectVolume != location.id))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            if location.url == sidebar.trashDirectory {
                Button(L10n.text("清空垃圾桶…"), role: .destructive, action: confirmEmptyTrash)
                    .disabled(browser.isUpdatingFiles)
            } else if canEject {
                Button(L10n.text("退出「%@」", location.name), systemImage: Self.ejectSymbol) { eject(location) }
                    .disabled(sidebar.isEjectingVolume)
            } else if sidebar.canRemove(location) {
                Button(L10n.text("從側邊欄移除"), systemImage: "minus.circle") { sidebar.remove(location) }
            }
        }
        .overlay(alignment: .trailing) {
            if canEject {
                let title = L10n.text("退出「%@」", location.name)
                let isHovered = hoveredEjectVolume == location.id && !sidebar.isEjectingVolume
                Button { eject(location) } label: {
                    Image(systemName: Self.ejectSymbol)
                        .font(.system(size: panelIconSize - 4))
                        .foregroundStyle(Color(nsColor: isHovered ? .secondaryLabelColor : .tertiaryLabelColor))
                        .frame(width: rowHeight, height: rowHeight)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(sidebar.isEjectingVolume)
                .accessibilityLabel(title)
                .help(title)
                .onHover { hovered in
                    if hovered { hoveredEjectVolume = location.id }
                    else if hoveredEjectVolume == location.id { hoveredEjectVolume = nil }
                }
                .onDisappear {
                    if hoveredEjectVolume == location.id { hoveredEjectVolume = nil }
                }
                .padding(.trailing, 5)
            }
        }
    }

    private func eject(_ location: BrowserLocation) {
        let sidebar = browser.sidebar
        Task {
            do {
                try await sidebar.eject(location)
            } catch {
                ejectError = (L10n.text("無法退出「%@」", location.name), error.localizedDescription)
            }
        }
    }

    private func label(_ title: String, symbol: String, selected: Bool) -> some View {
        label(title, selected: selected) {
            Image(systemName: symbol)
                .font(.system(size: iconSize))
        }
    }

    private func label<Icon: View>(_ title: String, selected: Bool, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 5) {
            icon()
                .foregroundStyle(Color.accentColor)
                .frame(width: iconSize + 3)
            Text(title)
                .font(settings.panelFont(size: panelTextSize, weight: selected ? .semibold : .regular))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(height: rowHeight)
        .padding(.horizontal, 9)
    }
}
