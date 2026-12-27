import SwiftUI

struct FileCommands: View {
    let browser: FileBrowser
    let items: Set<URL>
    let cleanupInstaller: Bool

    var body: some View {
        if !items.isEmpty {
            if !browser.showsTrash {
                Button(L10n.text("開啟")) { browser.openItems(items) }
                if browser.canOpenInNewTabs(items) {
                    Button(L10n.text("在新分頁中開啟")) { browser.openInNewTabs(items) }
                }
                OpenWithMenu(browser: browser, items: items).id(items)
                if items.count == 1, let item = items.first, DiskImageInstall.canInstall(item) {
                    Button(L10n.text("安裝到「應用程式」")) {
                        browser.installSelectedApplication(item, cleanupInstaller: cleanupInstaller)
                    }
                    .disabled(browser.isUpdatingFiles)
                }
            }
            Button(L10n.text("快速查看")) { browser.showPreview(items) }
            Button(L10n.text("取得資訊")) { browser.showInfo(items) }
            Button(L10n.text("在 Finder 中顯示")) { browser.revealInFinder(items) }
            if !browser.terminalFolders(for: items).isEmpty {
                Button(L10n.text("在終端機開啟")) { browser.openInTerminal(items) }
            }
            if !browser.showsTrash {
                Button(L10n.text("分享…")) { browser.shareItems(items) }
            }
            Divider()

            if browser.showsTrash {
                Button(L10n.text("放回原處")) { browser.putBackItems(items) }
                    .disabled(browser.isUpdatingFiles || !browser.canPutBack(items))
                Button(L10n.text("複製路徑")) { browser.copyPaths(items) }
            } else {
                Button(L10n.text("複製")) { browser.copyItems(items) }
                Button(L10n.text("複製路徑")) { browser.copyPaths(items) }
                Button(L10n.text("製作副本")) { browser.duplicateItems(items) }
                    .disabled(browser.isUpdatingFiles)
                if items.count == 1, let item = items.first {
                    Button(L10n.text("重新命名")) { browser.beginEditing(.rename(item)) }
                        .disabled(browser.isUpdatingFiles)
                } else {
                    Button(L10n.text("重新命名 %@ 個項目…", String(describing: items.count))) {
                        browser.beginEditing(.renameItems(browser.batchRenameTargets(items)))
                    }
                    .disabled(browser.isUpdatingFiles)
                }
                Button(L10n.text("製作替身")) { browser.makeAliases(items) }
                    .disabled(browser.isUpdatingFiles)
                Button(L10n.text("壓縮")) { browser.compressItems(items) }
                    .disabled(browser.isUpdatingFiles)
                Button(L10n.text("加入暫存架")) { browser.addToShelf(items) }
                tagsMenu
            }
            Divider()
        } else if browser.isBrowsingFolder {
            Button(L10n.text("取得資訊")) { browser.showInfo() }
            if !browser.terminalFolders(for: items).isEmpty {
                Button(L10n.text("在終端機開啟")) { browser.openInTerminal(items) }
            }
            if !browser.showsTrash {
                Button(L10n.text("新增標籤…")) { browser.beginEditing(.createTag([])) }
                    .disabled(browser.isUpdatingFiles)
            }
            Divider()
        }

        if !browser.showsTrash {
            Button(L10n.text("貼上項目")) { browser.pasteItems(cleanupInstaller: cleanupInstaller) }
                .disabled(!browser.canPasteItems)
            Button(L10n.text("將項目移到這裡")) { browser.moveItemsHere() }
                .disabled(!browser.canPasteItems)
            Button(L10n.text("新增資料夾")) { browser.beginEditing(.createFolder) }
                .disabled(browser.isUpdatingFiles || !browser.isBrowsingFolder)
        }
        Button(L10n.text("前往資料夾…")) { browser.beginEditing(.goToFolder) }
            .disabled(browser.isUpdatingFiles)
        Toggle(L10n.text("顯示隱藏項目"), isOn: Binding(get: { browser.showsHidden }, set: browser.setShowsHidden))

        if !items.isEmpty {
            Divider()
            if browser.showsTrash {
                Button(L10n.text("立即刪除…"), role: .destructive) { browser.requestDeleteImmediately(items) }
                    .disabled(browser.isUpdatingFiles)
            } else {
                Button(L10n.text("移到垃圾桶"), role: .destructive) { browser.trashItems(items) }
                    .disabled(browser.isUpdatingFiles)
            }
        }
    }

    private var tagsMenu: some View {
        let listed = browser.entries(matching: items)
        let targets = listed.map(\.url)
        return FileTagSelectionReader(browser: browser, targets: targets, listed: listed) { tags in
            Menu(L10n.text("標籤")) {
                if let tags {
                    FileTagToggleButtons(selection: tags) { browser.setTag($0, applied: $1, on: targets) }
                    if !tags.menu.isEmpty { Divider() }
                } else {
                    Text(L10n.text("載入中…"))
                }
                Button(L10n.text("新增標籤…")) {
                    browser.beginEditing(.createTag(items))
                }
                if let tags, !tags.applied.isEmpty {
                    Button(L10n.text("清除標籤"), role: .destructive) {
                        browser.clearTags(on: targets)
                    }
                }
            }
        }
        .disabled(browser.isUpdatingFiles)
    }
}

private struct OpenWithMenu: View {
    let browser: FileBrowser
    let items: Set<URL>
    @State private var apps: [FileBrowser.CompatibleApplication]?
    @State private var lookup: Task<Void, Never>?

    var body: some View {
        Menu(L10n.text("開啟檔案的應用程式")) {
            if let apps {
                if let defaultApp = apps.first(where: \.isDefault) {
                    Button(L10n.text("%@（預設）", defaultApp.name)) {
                        browser.openItems(items, with: defaultApp.url)
                    }
                    if apps.count > 1 { Divider() }
                }
                ForEach(apps.filter { !$0.isDefault }) { app in
                    Button(app.name) { browser.openItems(items, with: app.url) }
                }
                if !apps.isEmpty { Divider() }
            } else {
                Text(L10n.text("載入中…"))
            }
            Button(L10n.text("其他…")) { browser.chooseApplicationToOpen(items) }
                .onAppear {
                    lookup = browser.loadCompatibleApplications(for: items) { apps = $0 }
                }
                .onDisappear { lookup?.cancel() }
        }
    }
}

struct FileNameEditor: View {
    @Bindable var browser: FileBrowser
    let request: BrowserEdit
    let textSize: CGFloat
    let fontStyle: PanelFontStyle

    var body: some View {
        HStack(spacing: 9) {
            Text(request.title)
                .font(.system(size: textSize, weight: .semibold))
            if request.showsTagColorPicker {
                TagColorPalettePicker(selection: $browser.editTagColor, dotSize: max(11, textSize - 1))
            }
            PanelTextField(text: $browser.editText,
                           purpose: .edit(selection: browser.initialEditSelection, submit: browser.commitEditing),
                           placeholder: request.placeholder, textSize: textSize, fontStyle: fontStyle)
                .frame(maxWidth: .infinity)
            Button(L10n.text("取消"), role: .cancel, action: browser.cancelEditing)
            Button(L10n.text("確定"), action: browser.commitEditing)
                .buttonStyle(.borderedProminent)
        }
        .font(.system(size: textSize))
        .controlSize(.small)
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(.primary.opacity(0.045))
    }
}
