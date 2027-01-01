import AppKit
import SwiftUI

private struct FileSelectionEffect: ViewModifier {
    let browser: FileBrowser
    let onChange: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: browser.selection, onChange)
    }
}

private struct FileStatusText: View {
    let browser: FileBrowser
    let itemCount: Int

    var body: some View { Text(message) }

    private var message: String {
        if browser.isUpdatingFiles { return L10n.text("正在處理檔案…") }
        if browser.isLoading || browser.isAwaitingMatches { return L10n.text("正在讀取…") }
        let locale = L10n.locale
        let selectedCount = browser.selection.count
        return selectedCount > 0
            ? L10n.text("已選取 %@ 個", selectedCount.formatted(.number.locale(locale)))
            : L10n.text("%@ 個項目", itemCount.formatted(.number.locale(locale)))
    }
}

private struct TrashProgressBar: View {
    let progress: FileOperationHistory.TrashProgress
    let font: Font

    var body: some View {
        let label: String
        let fraction: Double?
        switch progress.current {
        case .preparing:
            label = L10n.text("正在準備清空垃圾桶…")
            fraction = nil
        case .removing(let name, let value):
            label = L10n.text("正在刪除「%@」…", name)
            fraction = value
        case .authorizing:
            label = L10n.text("正在處理需要授權的項目…")
            fraction = nil
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let fraction {
                    Text(fraction.formatted(.percent.locale(L10n.locale))).monospacedDigit()
                }
            }
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .accessibilityLabel(label)
        }
        .font(font)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

struct BrowserPanel: View {
    let tabs: BrowserTabs
    @Bindable var settings: NotchSettings
    let quickLookSources: QuickLookSources
    var close: () -> Void
    var openSettings: () -> Void
    var confirmEmptyTrash: () -> Void
    var onFileSelectionChange: () -> Void
    let clipboardPaste: ClipboardPaste
    var resizeHandle: PanelResizeHandle
    var onFileDragEnded: () -> Void
    var onShelfDragMoved: (NSPoint) -> Void = { _ in }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sidebarDragStart: Double?
    @State private var draggedSidebarWidth: Double?

    private let sidebarDividerWidth: CGFloat = 7
    private var browser: FileBrowser { tabs.active.browser }
    private var displayModeSelection: Binding<FileDisplayMode> {
        let browser = browser
        return Binding(get: { browser.displayMode }, set: browser.setDisplayMode)
    }
    private var clipboardHistory: ClipboardHistory { tabs.clipboardHistory }
    private var preset: PanelStylePreset { settings.appearance.preset(for: colorScheme) }
    private var panelIconSize: CGFloat { settings.interfaceSize.panelIcon }
    private var panelTextSize: CGFloat { settings.interfaceSize.panelText }
    private var toolbarScale: CGFloat { panelIconSize / NSFont.systemFontSize }
    private var toolbarHeight: CGFloat { 46 * toolbarScale }
    private var toolbarButtonSide: CGFloat { 28 * toolbarScale }
    private var toolbarGroupInset: CGFloat { 2 * toolbarScale }
    private var tabBarHeight: CGFloat { panelTextSize + 15 }
    private var tabBarTextSize: CGFloat { max(11, panelTextSize - 1) }
    private var tabBarIconSize: CGFloat { max(11, panelTextSize - 1) }
    private var sidebarMinimumWidth: Double {
        let controlsWidth = 3 * (toolbarButtonSide + 4) + 16
        return max(NotchSettings.sidebarWidths.lowerBound, Double(controlsWidth))
    }
    private var browserMinimumWidth: Double {
        // Reserve space for the controls and the folder title before moving the view modes into the menu.
        max(371, Double(9 * toolbarButtonSide + 4 * toolbarGroupInset + 85))
    }

    var body: some View {
        GeometryReader { geometry in
            let availableWidth = Double(geometry.size.width - sidebarDividerWidth)
            let maximum = min(NotchSettings.sidebarWidths.upperBound,
                              max(sidebarMinimumWidth, availableWidth - browserMinimumWidth))
            let width = min(max(draggedSidebarWidth ?? settings.sidebarWidth, sidebarMinimumWidth), maximum)
            HStack(spacing: 0) {
                BrowserSidebar(
                    tabs: tabs,
                    settings: settings,
                    preset: preset,
                    toolbarHeight: toolbarHeight,
                    toolbarButtonSide: toolbarButtonSide,
                    panelIconSize: panelIconSize,
                    panelTextSize: panelTextSize,
                    close: close,
                    openSettings: openSettings,
                    confirmEmptyTrash: confirmEmptyTrash,
                    releaseSearchFocus: { browser.search.isFocused = false }
                )
                .frame(width: width)
                sidebarDivider(width: width, maximum: maximum)
                browserPane
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            RoundedRectangle(cornerRadius: 23, style: .continuous)
                .strokeBorder(.primary.opacity(0.13), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .leading) {
            resizeHandle.at(.left).frame(width: 6).padding(.vertical, 16)
        }
        .overlay(alignment: .trailing) {
            resizeHandle.at(.right).frame(width: 6).padding(.vertical, 16)
        }
        .overlay(alignment: .bottomLeading) {
            resizeHandle.at(.bottomLeft).frame(width: 12, height: 16)
        }
        .overlay(alignment: .bottomTrailing) {
            resizeHandle.at(.bottomRight).frame(width: 12, height: 16)
        }
        .environment(\.quickLookSources, quickLookSources)
        .environment(\.panelStyle, preset)
        .accentColor(settings.appearance.accentColor(for: colorScheme))
        .tint(settings.appearance.accentColor(for: colorScheme))
        .fontDesign(settings.appearance.fontStyle.design)
        .modifier(FileSelectionEffect(browser: browser, onChange: onFileSelectionChange))
        .onChange(of: settings.showsClipboardInSidebar) { _, visible in
            if !visible { tabs.closeClipboard() }
        }
        .sheet(item: Binding(
            get: { browser.inspectedItems },
            set: { browser.inspectedItems = $0 }
        )) { request in
            FileInfoView(request: request, browser: browser, settings: settings)
        }
    }

    private var browserPane: some View {
        let clipboard = tabs.showsClipboard ? clipboardHistory.timeline : nil
        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    if let clipboard {
                        clipboardToolbar(current: clipboard.current)
                    } else {
                        toolbar
                    }
                    if tabs.items.count > 1 {
                        tabBar
                    }
                }
                .background(preset.contentColor)
                if tabs.shelf.isVisible {
                    Divider()
                    ShelfStrip(shelf: tabs.shelf, tabs: tabs, settings: settings,
                               onFileDragMoved: onShelfDragMoved, onFileDragEnded: onFileDragEnded)
                    if clipboard == nil && browser.editing == nil { Divider() }
                }
            }
            .overlay { ShelfDropRegion(shelf: tabs.shelf) }
            if let clipboard {
                Divider()
                ClipboardContentsView(rows: clipboard.rows, history: clipboardHistory,
                                      panelSearch: tabs.activeSearch,
                                      interfaceSize: settings.interfaceSize,
                                      fontStyle: settings.appearance.fontStyle,
                                      listWidth: $settings.clipboardListWidth,
                                      clipboardPaste: clipboardPaste)
                .background(preset.contentColor)
            } else {
                folderContents
            }
            if let progress = browser.trashProgress {
                TrashProgressBar(progress: progress, font: settings.panelFont(size: panelTextSize - 1))
            }
        }
        .background(preset.windowColor)
    }

    @ViewBuilder
    private var folderContents: some View {
        let listing = browser.listing
        if let request = browser.editing {
            Divider()
            FileNameEditor(browser: browser, request: request, textSize: panelTextSize,
                           fontStyle: settings.appearance.fontStyle)
                .id(browser.editGeneration)
            Divider()
        }
        FileList(browser: browser, settings: settings, listing: listing,
                 releaseSearchFocus: { browser.search.isFocused = false }, onFileDragEnded: onFileDragEnded,
                 columnCustomization: settings.fileListColumnStorage(for: browser.destination))
            .defaultAppStorage(settings.defaults)
            // Building the list's native table is slow, so the list keeps it for the next folder.
            .id(listing.displayMode == .list ? nil : browser.destination)
            .id(tabs.active.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(preset.contentColor)
        Divider()
        if browser.showsTrash, browser.trashProgress == nil, let request = browser.trashRecovery {
            TrashRecoveryBanner(request: request, browser: browser,
                                font: settings.panelFont(size: panelTextSize - 1))
            Divider()
        }
        BrowserPathBar(tabs: tabs, settings: settings, panelIconSize: panelIconSize,
                       panelTextSize: panelTextSize, confirmEmptyTrash: confirmEmptyTrash)
        if browser.trashProgress == nil { footer(for: listing) }
    }

    private func clipboardToolbar(current: ClipboardSnapshot?) -> some View {
        PanelGlassToolbar {
            HStack(spacing: 9) {
                toolbarButton(L10n.text("返回目前的資料夾"), symbol: "chevron.backward", action: tabs.closeClipboard)
                Text(L10n.text("剪貼簿"))
                    .font(settings.panelFont(size: panelTextSize + 2, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let row = current.map(ClipboardHistory.Row.current),
                   case .folder(let available) = clipboardPaste.destination(for: row) {
                    Button(L10n.text("貼到目前資料夾")) {
                        Task { await clipboardPaste.paste(row) }
                    }
                    .disabled(!available)
                    .help(browser.title)
                }
                ShelfButton(shelf: tabs.shelf, side: toolbarButtonSide, symbolSize: panelIconSize)
            }
            .padding(.horizontal, 12)
            .frame(height: toolbarHeight)
        }
    }

    private func sidebarDivider(width: Double, maximum: Double) -> some View {
        let lowerBound = sidebarMinimumWidth
        let divider = Rectangle()
            .fill(preset.windowColor)
            .frame(width: sidebarDividerWidth)
            .overlay {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1)
            }
            .contentShape(.rect)
        return divider.columnResizePointer()
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = sidebarDragStart ?? width
                        sidebarDragStart = start
                        draggedSidebarWidth = min(maximum, max(lowerBound, start + Double(drag.translation.width)))
                    }
                    .onEnded { _ in
                        if let draggedSidebarWidth { settings.sidebarWidth = draggedSidebarWidth }
                        draggedSidebarWidth = nil
                        sidebarDragStart = nil
                    }
            )
            .accessibilityLabel(L10n.text("側邊欄寬度"))
            .accessibilityValue(L10n.text("%@ 點", String(describing: Int(width.rounded()))))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: settings.sidebarWidth = min(maximum, width + 10)
                case .decrement: settings.sidebarWidth = max(lowerBound, width - 10)
                @unknown default: break
                }
            }
    }

    private var toolbar: some View {
        GeometryReader { geometry in
            PanelGlassToolbar { toolbarContent(width: geometry.size.width) }
                .animation(filterAnimation, value: browser.search.isVisible)
        }
        .frame(height: toolbarHeight)
    }

    private func toolbarContent(width: CGFloat) -> some View {
        let spacing: CGFloat = 9
        let trailingSpacing: CGFloat = 5
        let inset: CGFloat = 12
        let titleWidth: CGFloat = 112
        let minimumSearchWidth: CGFloat = 112
        let showsNewTab = tabs.items.count == 1
        let leadingControls = 4 * toolbarButtonSide + spacing + 2 * toolbarGroupInset + 1
        let newTabWidth = showsNewTab ? toolbarButtonSide + trailingSpacing : 0
        let reservedWidth = leadingControls + newTabWidth + 3 * spacing + 2 * inset + titleWidth
        let viewModesWidth = CGFloat(FileDisplayMode.allCases.count) * toolbarButtonSide + 2 * toolbarGroupInset + spacing
        let toolbarWidth = browser.search.isVisible
            ? reservedWidth + viewModesWidth + minimumSearchWidth
            : reservedWidth - titleWidth + viewModesWidth + toolbarButtonSide + 32
        let showsViewModes = width >= toolbarWidth
        let availableSearchWidth = width - reservedWidth - (showsViewModes ? viewModesWidth : 0)
        let searchWidth = min(224 * toolbarScale, max(minimumSearchWidth, availableSearchWidth))
        return HStack(spacing: spacing) {
            historyButtons

            Text(browser.title)
                .font(settings.panelFont(size: panelTextSize + 2, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
                .help(browser.title)
                .frame(maxWidth: .infinity, alignment: .leading)

            ShelfButton(shelf: tabs.shelf, side: toolbarButtonSide, symbolSize: panelIconSize)
            fileActions(includesDisplayModes: !showsViewModes)
            if showsViewModes { displayModeButtons }

            HStack(spacing: trailingSpacing) {
                if showsNewTab {
                    toolbarButton(L10n.text("新增分頁"), symbol: "plus", action: tabs.add)
                }
                searchControl(expandedWidth: searchWidth)
            }
        }
        .padding(.horizontal, inset)
        .frame(height: toolbarHeight)
    }

    private var filterAnimation: Animation? {
        guard !reduceMotion, settings.animation != .off else { return nil }
        return .easeInOut(duration: 0.20 / settings.animation.rate)
    }

    private func searchControl(expandedWidth: CGFloat) -> some View {
        ZStack(alignment: .trailing) {
            if browser.search.isVisible {
                filterBar.id(tabs.active.id).transition(.opacity)
            } else {
                toolbarButton(L10n.text("篩選此資料夾"), symbol: "magnifyingglass", action: browser.search.focus)
                    .transition(.opacity)
            }
        }
        .frame(width: browser.search.isVisible ? expandedWidth : toolbarButtonSide, height: toolbarButtonSide)
    }

    private var historyButtons: some View {
        toolbarGroup {
            HStack(spacing: 0) {
                groupedToolbarButton(L10n.text("上一個資料夾"), symbol: "chevron.backward",
                                     isEnabled: browser.canGoBack, action: tabs.goBack)
                Divider().frame(height: 13 * toolbarScale).accessibilityHidden(true)
                groupedToolbarButton(L10n.text("下一個資料夾"), symbol: "chevron.forward",
                                     isEnabled: browser.canGoForward, action: tabs.goForward)
            }
        }
    }

    private var displayModeButtons: some View {
        let selection = displayModeSelection
        let selectedMode = selection.wrappedValue
        return toolbarGroup {
            HStack(spacing: 0) {
                ForEach(FileDisplayMode.allCases, id: \.self) { mode in
                    groupedToolbarButton(mode.title, symbol: mode.symbol, selected: mode == selectedMode) {
                        selection.wrappedValue = mode
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("檔案顯示方式"))
    }

    @ViewBuilder
    private func toolbarGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let group = content().padding(.horizontal, toolbarGroupInset).fixedSize()
        if #available(macOS 26, *) {
            group.glassEffect(.regular.interactive(), in: .capsule)
        } else {
            group
                .background(.primary.opacity(0.045), in: Capsule())
                .overlay { Capsule().strokeBorder(.primary.opacity(0.09)).allowsHitTesting(false) }
        }
    }

    private func groupedToolbarButton(_ title: String, symbol: String, selected: Bool = false,
                                      isEnabled: Bool = true, action: @escaping () -> Void) -> some View {
        let isDark = colorScheme == .dark
        let selectedGlyph = isDark ? Color.white : Color.black
        return Button(action: action) {
            toolbarSymbol(symbol)
                .foregroundStyle(selected ? selectedGlyph : .primary)
                .opacity(isEnabled ? 1 : 0.4)
                .frame(width: toolbarButtonSide, height: toolbarButtonSide)
                .background {
                    if selected {
                        Circle()
                            .fill(isDark ? Color(white: 0.35) : Color.black.opacity(0.06))
                            .overlay { Circle().strokeBorder(selectedGlyph.opacity(isDark ? 0.12 : 0.06)) }
                            .padding(toolbarGroupInset)
                    }
                }
                .contentShape(.rect)
                .modifier(GroupedToolbarButtonHover(inset: toolbarGroupInset, enabled: isEnabled && !selected))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
    }

    private var tabBar: some View {
        PanelGlassToolbar {
            HStack(spacing: 5) {
                BrowserTabStrip(tabs: tabs, height: tabBarHeight, iconSize: tabBarIconSize, textSize: tabBarTextSize)
                toolbarButton(L10n.text("新增分頁"), symbol: "plus",
                              side: tabBarHeight, symbolSize: tabBarIconSize, action: tabs.add)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private func fileActions(includesDisplayModes: Bool) -> some View {
        let menu = Menu {
            if includesDisplayModes {
                Picker(L10n.text("檔案顯示方式"), selection: displayModeSelection) {
                    ForEach(FileDisplayMode.allCases, id: \.self) { mode in
                        Label(mode.title, systemImage: mode.symbol).tag(mode)
                    }
                }
                Divider()
            }
            Menu(L10n.text("排序方式")) {
                let usesPreferredSort = browser.tableSortOrder.isEmpty
                ForEach(FileSort.allCases, id: \.self) { option in
                    Button {
                        browser.selectSort(option)
                    } label: {
                        if usesPreferredSort && settings.fileSort == option {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
                Divider()
                Toggle(L10n.text("將資料夾保持在最上方"), isOn: $settings.foldersFirst)
            }
            Divider()
            if browser.canPinFolder {
                Button(browser.isPinned ? L10n.text("從側欄移除") : L10n.text("加入側欄"), action: browser.toggleFavorite)
                Divider()
            }
            FileCommands(browser: browser, items: browser.selection, cleanupInstaller: settings.cleansDiskImageAfterInstall)
        } label: {
            Color.clear
                .frame(width: toolbarButtonSide, height: toolbarButtonSide)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: toolbarButtonSide, height: toolbarButtonSide)
        .overlay {
            toolbarSymbol("ellipsis")
                .foregroundStyle(Color.primary)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityLabel(L10n.text("檔案操作"))
        .help(L10n.text("檔案操作"))

        return glassCircle(menu)
    }

    private var filterBar: some View {
        @Bindable var search = browser.search
        let isEmpty = search.query.isEmpty
        let field = HStack(spacing: 6) {
            toolbarSymbol("magnifyingglass")
                .foregroundStyle(.secondary)
            PanelTextField(text: $search.query, purpose: .search(focused: $search.isFocused),
                           placeholder: L10n.text("搜尋"), accessibilityLabel: L10n.text("篩選此資料夾"),
                           textSize: panelTextSize, fontStyle: settings.appearance.fontStyle)
                .frame(maxWidth: .infinity)
            if browser.isBrowsingFolder, !browser.showsTrash {
                let includes = browser.searchesSubfolders
                Button(L10n.text("包含子資料夾"), systemImage: includes ? "folder.fill.badge.plus" : "folder.badge.plus") {
                    browser.setSearchesSubfolders(!includes)
                }
                .labelStyle(.iconOnly)
                .imageScale(.medium)
                .font(.system(size: panelIconSize, weight: .regular))
                .buttonStyle(.plain)
                .foregroundStyle(includes ? Color.accentColor : .secondary)
                .help(L10n.text("包含子資料夾"))
                .accessibilityAddTraits(includes ? .isSelected : [])
            }
            Button(L10n.text(isEmpty ? "完成" : "清除篩選"), systemImage: "xmark.circle.fill",
                   action: search.clearOrHide)
                .labelStyle(.iconOnly)
                .imageScale(.medium)
                .font(.system(size: panelIconSize, weight: .regular))
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
        .font(settings.panelFont(size: panelTextSize))
        .padding(.horizontal, 8 * toolbarScale)
        .frame(height: toolbarButtonSide)
        return searchFieldSurface(field)
            .overlay {
                Capsule()
                    .strokeBorder(search.isFocused ? Color.accentColor.opacity(0.8) : .clear, lineWidth: 2)
                    .allowsHitTesting(false)
            }
    }

    @ViewBuilder
    private func searchFieldSurface<Content: View>(_ field: Content) -> some View {
        if #available(macOS 26, *) {
            field.glassEffect(.regular.interactive(), in: .capsule)
        } else {
            field.background(.quaternary, in: Capsule())
        }
    }

    private func footer(for listing: FileListing) -> some View {
        HStack(spacing: 9) {
            let itemCount = listing.columns.isEmpty ? listing.entries.count : listing.entries(in: browser.activeColumn).count
            FileStatusText(browser: browser, itemCount: itemCount)
                .foregroundStyle(.secondary)
            if let error = browser.openError {
                Text(error)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help(error)
            }
            Spacer(minLength: 0)
            if listing.displayMode == .icons {
                NativeSlider(title: L10n.text("圖示大小"), value: $settings.gridIconSize,
                             bounds: NotchSettings.gridIconSizes)
                    .frame(width: 96)
                    .help(L10n.text("圖示大小"))
            }
        }
        .modifier(PanelFooterStyle(textSize: panelTextSize - 1))
    }

    private func toolbarButton(_ title: String, symbol: String, selected: Bool = false,
                               side: CGFloat? = nil, symbolSize: CGFloat? = nil,
                               action: @escaping () -> Void) -> some View {
        PanelToolbarButton(
            title: title,
            symbol: symbol,
            selected: selected,
            side: side ?? toolbarButtonSide,
            symbolSize: symbolSize ?? panelIconSize,
            action: action
        )
    }

    @ViewBuilder
    private func glassCircle<Control: View>(_ control: Control) -> some View {
        if #available(macOS 26, *) {
            control.glassEffect(.regular.interactive(), in: .circle)
        } else {
            control
        }
    }

    private func toolbarSymbol(_ name: String, size: CGFloat? = nil) -> some View {
        PanelToolbarSymbol(name: name, size: size ?? panelIconSize)
    }
}

private struct TrashRecoveryBanner: View {
    let request: TrashRemovalRequest
    let browser: FileBrowser
    let font: Font

    var body: some View {
        let hasApp = request.items.contains { ($0.name as NSString).pathExtension.lowercased() == "app" }
        let recoveryText = hasApp
            ? L10n.text("請檢查「App 管理」是否允許 Notch Finder 刪除其他 App，再按「重試」。也可以在 Finder 選取「立即刪除⋯」。")
            : L10n.text("你可以在 Finder 選取「立即刪除⋯」，或調整權限後重試。")
        VStack(alignment: .leading, spacing: 6) {
            Text(recoveryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if hasApp {
                    Button(L10n.text("App 管理設定⋯"), action: FileAccess.openAppManagementSettings)
                }
                Button(L10n.text("在 Finder 中顯示"), action: browser.revealRemainingTrashItems)
                Button(L10n.text("重試")) { browser.emptyTrash(retrying: request) }
            }
            .controlSize(.small)
            .disabled(browser.isUpdatingFiles)
        }
        .font(font)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
    }
}

struct PanelGlassToolbar<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 0) { content() }
        } else {
            content()
        }
    }
}

struct PanelToolbarSymbol: View {
    let name: String
    let size: CGFloat

    var body: some View {
        Image(systemName: name)
            .symbolRenderingMode(.monochrome)
            .imageScale(.medium)
            .font(.system(size: size, weight: .regular))
    }
}

struct PanelToolbarButton: View {
    let title: String
    let symbol: String
    var selected = false
    let side: CGFloat
    let symbolSize: CGFloat
    let action: () -> Void

    var body: some View {
        let button = Button(action: action) {
            PanelToolbarSymbol(name: symbol, size: symbolSize)
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                .frame(width: side, height: side)
                .contentShape(.circle)
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)

        if #available(macOS 26, *) {
            button.buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
        } else {
            button.buttonStyle(PanelButtonStyle(selected: selected, cornerRadius: side / 2))
        }
    }
}

private struct ShelfButton: View {
    let shelf: FileShelf
    let side: CGFloat
    let symbolSize: CGFloat

    var body: some View {
        PanelToolbarButton(
            title: shelf.isVisible ? L10n.text("隱藏暫存架") : L10n.text("顯示暫存架"),
            symbol: shelf.items.isEmpty ? "tray" : "tray.full",
            selected: shelf.isVisible || shelf.isDropTarget,
            side: side,
            symbolSize: symbolSize
        ) {
            shelf.isVisible.toggle()
        }
    }
}

private struct GroupedToolbarButtonHover: ViewModifier {
    let inset: CGFloat
    let enabled: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background {
                if enabled && isHovered {
                    let tint = colorScheme == .dark ? Color.white : Color.black
                    Circle().fill(tint.opacity(0.045)).padding(inset)
                }
            }
            .onHover { isHovered = $0 }
    }
}

struct PanelButtonStyle: ButtonStyle {
    var selected = false
    var cornerRadius: CGFloat = 8
    var accent: Color = .accentColor
    var highlightsOnHover = true

    func makeBody(configuration: Configuration) -> some View {
        PanelButtonLabel(configuration: configuration, selected: selected, cornerRadius: cornerRadius,
                         accent: accent, highlightsOnHover: highlightsOnHover)
    }
}

private struct PanelButtonLabel: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    let cornerRadius: CGFloat
    let accent: Color
    let highlightsOnHover: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .foregroundStyle(.primary)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(selected ? accent.opacity(0.15) : .primary.opacity(isEnabled && isHovered && highlightsOnHover ? 0.07 : 0))
            }
            .opacity(!isEnabled ? 0.35 : configuration.isPressed ? 0.68 : 1)
            .contentShape(.rect)
            .onHover { isHovered = $0 }
    }
}
