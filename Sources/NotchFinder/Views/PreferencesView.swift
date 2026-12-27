import AppKit
import ServiceManagement
import SwiftUI

private extension PreferencesPage {
    var title: String {
        switch self {
        case .triggers: L10n.text("一般")
        case .appearance: L10n.text("外觀")
        case .sidebar: L10n.text("側邊欄")
        case .browsing: L10n.text("檔案瀏覽")
        case .clipboard: L10n.text("剪貼簿")
        case .shortcuts: L10n.text("快捷鍵")
        case .about: L10n.text("關於")
        case .uninstall: L10n.text("解除安裝")
        }
    }

    var symbol: String {
        switch self {
        case .triggers: "gearshape"
        case .appearance: "circle.lefthalf.filled"
        case .sidebar: "sidebar.left"
        case .browsing: "folder"
        case .clipboard: "clipboard"
        case .shortcuts: "keyboard"
        case .about: "info.circle"
        case .uninstall: "trash"
        }
    }
}

struct PreferencesView: View {
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var sidebarFocused: Bool
    @State private var sidebarWidth: CGFloat = 216
    @GestureState private var sidebarDragOffset: CGFloat = 0
    @Bindable var settings: NotchSettings
    @Bindable var shortcuts: PanelShortcuts
    let tabs: BrowserTabs
    @Bindable var clipboardHistory: ClipboardHistory
    let updates: AppUpdates
    var restoreSize: () -> Void
    var saveSize: () -> Void
    var uninstall: () throws -> Void

    private let sidebarDividerWidth: CGFloat = 7

    private var selection: Binding<PreferencesPage?> {
        Binding(
            get: { settings.preferencesPage },
            set: { if let page = $0 { settings.preferencesPage = page } }
        )
    }

    var body: some View {
        let preset = settings.appearance.preset(for: colorScheme)
        let accent = settings.appearance.accentColor(for: colorScheme)
        let size = settings.interfaceSize
        let scale = size.preferencesScale
        let width = clampedSidebarWidth(sidebarWidth + sidebarDragOffset / scale) * scale
        HStack(spacing: 0) {
            sidebar(size: size, preset: preset, accent: accent)
                .frame(width: width)

            let page = settings.preferencesPage
            VStack(alignment: .leading, spacing: 0) {
                Text(page.title)
                    .font(settings.panelFont(size: size.panelText + 4, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 24 * scale)
                    .padding(.top, 18 * scale)

                Group {
                    switch page {
                    case .triggers: triggers
                    case .appearance: appearance
                    case .sidebar: SidebarPreferencesView(settings: settings, browser: tabs.active.browser)
                    case .browsing: browsing
                    case .clipboard: clipboard
                    case .shortcuts: keyBindings
                    case .about: AboutSettingsView()
                    case .uninstall: UninstallSettingsView(uninstall: uninstall)
                    }
                }
                .scrollContentBackground(preset == .native ? .automatic : .hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(preset.windowColor)
        }
        .overlay(alignment: .leading) {
            sidebarDivider(width: width, scale: scale, accent: accent)
                .offset(x: width - sidebarDividerWidth / 2)
        }
        .accentColor(accent)
        .tint(accent)
        .font(settings.panelFont(size: settings.interfaceSize.panelText))
    }

    @ViewBuilder
    private func sidebar(size: FileDisplaySize, preset: PanelStylePreset, accent: Color?) -> some View {
        let scale = size.preferencesScale
        if let accent {
            let cornerRadius: CGFloat = 8
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 4 * scale) {
                        ForEach(PreferencesPage.allCases, id: \.self) { page in
                            let selected = page == settings.preferencesPage
                            Button {
                                settings.preferencesPage = page
                                sidebarFocused = true
                            } label: {
                                sidebarLabel(page, size: size, selected: selected, accent: accent)
                                    .frame(maxWidth: .infinity, minHeight: 33 * scale, alignment: .leading)
                                    .padding(.horizontal, 8 * scale)
                            }
                            .buttonStyle(PanelButtonStyle(selected: selected, cornerRadius: cornerRadius, accent: accent))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .id(page)
                        }
                    }
                    .padding(.horizontal, 10 * scale)
                    .padding(.vertical, 9 * scale)
                }
                .focusable()
                .focused($sidebarFocused)
                .focusEffectDisabled()
                .onMoveCommand { direction in
                    let pages = PreferencesPage.allCases
                    guard let index = pages.firstIndex(of: settings.preferencesPage) else { return }
                    let next: Int
                    switch direction {
                    case .up: next = index - 1
                    case .down: next = index + 1
                    default: return
                    }
                    guard pages.indices.contains(next) else { return }
                    settings.preferencesPage = pages[next]
                    scroll.scrollTo(pages[next])
                }
            }
            .background(preset.windowColor)
            .accessibilityLabel(L10n.text("側邊欄"))
        } else {
            List(selection: selection) {
                ForEach(PreferencesPage.allCases, id: \.self) { page in
                    sidebarLabel(page, size: size)
                        .frame(minHeight: 23 * scale)
                        .tag(page)
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func sidebarLabel(_ page: PreferencesPage, size: FileDisplaySize,
                              selected: Bool = false, accent: Color? = nil) -> some View {
        Label {
            Text(page.title)
                .font(settings.panelFont(size: size.panelText, weight: selected ? .semibold : .regular))
                .lineLimit(1)
        } icon: {
            let symbol = Image(systemName: page.symbol)
            Group {
                if let accent { symbol.foregroundStyle(accent) }
                else { symbol }
            }
            .font(.system(size: size.panelIcon))
            .frame(width: 22 * size.preferencesScale)
        }
    }

    private func sidebarDivider(width: CGFloat, scale: CGFloat, accent: Color?) -> some View {
        let divider = Rectangle()
            .fill(accent?.opacity(0.3) ?? Color(nsColor: .separatorColor))
            .frame(width: 1)
            .frame(width: sidebarDividerWidth)
            .contentShape(.rect)

        return divider.columnResizePointer()
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .updating($sidebarDragOffset) { drag, offset, _ in offset = drag.translation.width }
                    .onEnded { drag in
                        sidebarWidth = clampedSidebarWidth(sidebarWidth + drag.translation.width / scale)
                    }
            )
            .accessibilityLabel(L10n.text("側邊欄寬度"))
            .accessibilityValue(L10n.text("%@ 點", String(describing: Int(width.rounded()))))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: sidebarWidth = clampedSidebarWidth(sidebarWidth + 10)
                case .decrement: sidebarWidth = clampedSidebarWidth(sidebarWidth - 10)
                @unknown default: break
                }
            }
    }

    private func clampedSidebarWidth(_ width: CGFloat) -> CGFloat {
        min(260, max(160, width))
    }

    private var triggers: some View {
        Form {
            Section {
                Picker(L10n.text("介面語言"), selection: $settings.interfaceLanguage) {
                    ForEach(InterfaceLanguage.allCases, id: \.self) { language in
                        Text(language.title).tag(language)
                    }
                }
                .pickerStyle(.menu)
            }

            Section(L10n.text("面板行為")) {
                Toggle(L10n.text("游標停在瀏海時展開"), isOn: $settings.hoverEnabled)
                delay(L10n.text("展開前停留"), value: $settings.hoverDelay)
                    .disabled(!settings.hoverEnabled)
                Toggle(L10n.text("游標離開後自動收合"), isOn: $settings.autoHide)
                delay(L10n.text("離開後等待"), value: $settings.hideDelay)
                    .disabled(!settings.autoHide)
            }

            Section(L10n.text("動畫")) {
                Picker(L10n.text("動畫速度"), selection: $settings.animation) {
                    ForEach(PanelAnimationSpeed.allCases, id: \.self) { speed in Text(speed.title).tag(speed) }
                }
            }

            Section(L10n.text("啟動")) {
                LoginItemSetting()
                Toggle(L10n.text("在 Dock 顯示"), isOn: $settings.showsDockIcon)
            }

            Section(L10n.text("軟體更新")) {
                Toggle(L10n.text("自動檢查更新"), isOn: $settings.checksForUpdates)
                Toggle(L10n.text("自動下載並安裝更新"), isOn: $settings.automaticallyUpdates)
                    .disabled(!settings.checksForUpdates)
                    .help(L10n.text("下載並驗證更新後，等你退出 Notch Finder 再安裝。"))
                Button(updates.manualCheckTitle, action: updates.checkManually)
                    .disabled(updates.manualCheckUnavailable)
                if settings.updateReadyToInstall {
                    Text(L10n.text("更新已就緒，退出 Notch Finder 後安裝。"))
                        .foregroundStyle(.secondary)
                }
            }

            Section(L10n.text("Agent 控制")) {
                Toggle(L10n.text("允許 Agent 控制"), isOn: $settings.allowsAgentAccess)
                Text(L10n.text("以你的帳號執行的程式可透過指令瀏覽、開啟、搬移檔案，或將檔案移到垃圾桶，範圍包含已授權給 Notch Finder 的資料夾。永久刪除與剪貼簿內容不開放。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(L10n.text("每次重新開啟 Notch Finder 後，第一次收到指令時會再次詢問。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if settings.allowsAgentAccess, let executable = Bundle.main.executablePath {
                    LabeledContent(L10n.text("指令說明")) {
                        Text(verbatim: "\"\(executable)\" agent help")
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                if let error = settings.agentAccessError {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
            }

            Section {
                Button(L10n.text("結束 Notch Finder")) {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var appearance: some View {
        AppearanceSettingsView(settings: settings, restoreSize: restoreSize, saveSize: saveSize)
    }

    private var browsing: some View {
        Form {
            Section(L10n.text("啟動位置")) {
                Picker(L10n.text("重新啟動後的位置"), selection: $settings.startupFolder) {
                    ForEach(StartupFolder.allCases, id: \.self) { folder in Text(folder.title).tag(folder) }
                }
                if settings.startupFolder == .custom {
                    LabeledContent(L10n.text("指定資料夾")) {
                        HStack {
                            Text(settings.customFolder.isEmpty ? L10n.text("尚未選取") : settings.customFolder)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(settings.customFolder)
                            Button(L10n.text("選擇…"), action: chooseFolder)
                        }
                    }
                }
            }
            Section(L10n.text("終端機")) {
                LabeledContent(L10n.text("在終端機開啟時使用")) {
                    HStack {
                        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: settings.terminalApp)
                        Text(app.map { FileManager.default.displayName(atPath: $0.path) } ?? settings.terminalApp)
                            .lineLimit(1)
                        Button(L10n.text("選擇…"), action: chooseTerminalApp)
                        if settings.terminalApp != NotchSettings.systemTerminal {
                            Button(L10n.text("還原")) { settings.terminalApp = NotchSettings.systemTerminal }
                        }
                    }
                }
            }
            Section(L10n.text("權限")) {
                LabeledContent(L10n.text("完全取用磁碟")) {
                    Button(L10n.text("打開系統設定…"), action: FileAccess.openSystemSettings)
                }
            }
            Section(L10n.text("顯示")) {
                Picker(L10n.text("預設顯示方式"), selection: $settings.defaultDisplayMode) {
                    ForEach(FileDisplayMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                }
                Picker(L10n.text("預設排序方式"), selection: $settings.fileSort) {
                    ForEach(FileSort.allCases, id: \.self) { sort in Text(sort.title).tag(sort) }
                }
                Toggle(L10n.text("將資料夾保持在最上方"), isOn: $settings.foldersFirst)
                Toggle(L10n.text("依加入日期將下載項目與垃圾桶分組"), isOn: $settings.groupsByAddedDate)
                Toggle(L10n.text("顯示隱藏項目"), isOn: $settings.showsHiddenItems)
            }
            Section(L10n.text("安裝")) {
                Toggle(L10n.text("安裝後退出磁碟並將 .dmg 移到垃圾桶"), isOn: $settings.cleansDiskImageAfterInstall)
                Text(L10n.text("Notch Finder 執行時，在 Finder 將單一 App 從 .dmg 拖到「應用程式」，或使用 Notch Finder 的安裝指令，皆會在安裝後清理。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var clipboard: some View {
        Form {
            Section(L10n.text("剪貼簿歷史")) {
                Toggle(L10n.text("記錄歷史"), isOn: Binding(get: { clipboardHistory.isRecording }, set: clipboardHistory.setRecording))
                Picker(L10n.text("保留期限"), selection: $clipboardHistory.retention) {
                    ForEach(ClipboardRetention.allCases, id: \.self) { period in
                        Text(period.title).tag(period)
                    }
                }
                Picker(L10n.text("項目上限"), selection: $clipboardHistory.entryLimit) {
                    ForEach(ClipboardHistoryStore.entryLimits, id: \.self) { limit in
                        Text(limit.formatted(.number.locale(L10n.locale))).tag(limit)
                    }
                }
                Text(L10n.text("歷史只儲存在這台 Mac，從該項目上次複製時起算。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(L10n.text("清除記錄"), role: .destructive) {
                    clipboardHistory.clear()
                }
                .disabled(clipboardHistory.entries.isEmpty)
            }
            Section(L10n.text("不記錄的 App")) {
                ForEach(clipboardHistory.excludedApps, id: \.self) { identifier in
                    let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)
                    LabeledContent {
                        Button(L10n.text("移除"), systemImage: "minus.circle") {
                            clipboardHistory.setExcluded(false, app: identifier)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    } label: {
                        Label {
                            Text(app.map { FileManager.default.displayName(atPath: $0.path) } ?? identifier)
                        } icon: {
                            if let app {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 18, height: 18)
                            } else {
                                Image(systemName: "app.dashed")
                            }
                        }
                    }
                }
                Button(L10n.text("加入 App…"), action: chooseExcludedClipboardApp)
                Text(L10n.text("記錄歷史時，從這些 App 複製的內容不會儲存，也不會顯示在剪貼簿中。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if clipboardHistory.storageFailed {
                Label(L10n.text("無法存取本機剪貼簿歷史"), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func chooseTerminalApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.directoryURL = DiskImageInstall.applicationsDirectory
        panel.prompt = L10n.text("選擇")
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let identifier = panel.url.flatMap(Bundle.init(url:))?.bundleIdentifier else { return }
            settings.terminalApp = identifier
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private func chooseExcludedClipboardApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = DiskImageInstall.applicationsDirectory
        panel.prompt = L10n.text("加入")
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK else { return }
            for identifier in panel.urls.compactMap({ Bundle(url: $0)?.bundleIdentifier }) {
                clipboardHistory.setExcluded(true, app: identifier)
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private var keyBindings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("點擊右側的快捷鍵，再按下新的組合。按 Esc 取消錄製。"))
                .font(.callout)
                .foregroundStyle(.secondary)
            if let error = shortcuts.error {
                Text(error).font(.callout).foregroundStyle(.red)
            } else if !shortcuts.globalAvailable {
                Text(L10n.text("全域快捷鍵尚未註冊，請選擇另一組按鍵。"))
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            List(PanelCommand.allCases, id: \.self) { command in
                LabeledContent(command.title) {
                    Button(shortcuts.recording == command ? L10n.text("按下快捷鍵…") : shortcuts[command].display) {
                        if shortcuts.recording == command { shortcuts.cancelRecording() }
                        else { shortcuts.startRecording(command) }
                    }
                    .buttonStyle(.bordered)
                    .font(.system(.callout, design: .monospaced))
                    .accessibilityLabel(L10n.text("修改%@的快捷鍵", String(describing: command.title)))
                }
                .padding(.vertical, 2)
            }
            .listStyle(.bordered)

            Button(L10n.text("恢復預設快捷鍵"), action: shortcuts.reset)
        }
        .padding(18)
        .onDisappear(perform: shortcuts.cancelRecording)
    }

    private func delay(_ title: String, value: Binding<Double>) -> some View {
        let snappedValue = Binding(
            get: { value.wrappedValue },
            set: {
                let rounded = ($0 * 100).rounded() / 100
                if value.wrappedValue != rounded { value.wrappedValue = rounded }
            }
        )
        return LabeledContent(title) {
            HStack(spacing: 9) {
                NativeSlider(title: title, value: snappedValue, bounds: 0...1)
                    .frame(width: 196)
                Text(L10n.text("%@ 毫秒", String(describing: Int((value.wrappedValue * 1000).rounded()))))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .trailing)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L10n.text("選擇")
        if !settings.customFolder.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: settings.customFolder, isDirectory: true)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window) { result in
                if result == .OK, let url = panel.url { settings.customFolder = url.path }
            }
        }
    }
}

private struct LoginItemSetting: View {
    @State private var status = SMAppService.mainApp.status
    @State private var error: String?

    var body: some View {
        Toggle(L10n.text("登入時啟動"), isOn: Binding(
            get: { status == .enabled || status == .requiresApproval },
            set: setEnabled
        ))
        .onAppear { status = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }

        if status == .requiresApproval {
            LabeledContent(L10n.text("等待 macOS 核准")) {
                Button(L10n.text("開啟登入項目")) { SMAppService.openSystemSettingsLoginItems() }
            }
        }
        if let error { Text(error).font(.callout).foregroundStyle(.red) }
    }

    private func setEnabled(_ enabled: Bool) {
        error = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            self.error = error.localizedDescription
        }
        status = SMAppService.mainApp.status
    }
}
