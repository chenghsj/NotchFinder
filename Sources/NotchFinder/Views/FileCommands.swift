import SwiftUI

struct FileCommands: View {
    let browser: FileBrowser
    let items: Set<URL>
    let cleanupInstaller: Bool

    var body: some View {
        if !items.isEmpty {
            if !browser.showsTrash {
                Button(L10n.text("開啟")) { browser.openItems(items) }
                openWithMenu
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
                }
                Button(L10n.text("壓縮")) { browser.compressItems(items) }
                    .disabled(browser.isUpdatingFiles)
                tagsMenu
            }
            Divider()
        } else if browser.isBrowsingFolder {
            Button(L10n.text("取得資訊")) { browser.showInfo() }
            if !browser.showsTrash {
                Button(L10n.text("新增標籤…")) { browser.beginEditing(.createTag([])) }
                    .disabled(browser.isUpdatingFiles)
            }
            Divider()
        }

        if !browser.showsTrash {
            Button(L10n.text("貼上項目")) { browser.pasteItems(cleanupInstaller: cleanupInstaller) }
                .disabled(browser.isUpdatingFiles || !browser.isBrowsingFolder)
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

    @ViewBuilder
    private var openWithMenu: some View {
        let apps = browser.compatibleApplications(for: items)
        Menu(L10n.text("開啟檔案的應用程式")) {
            if let defaultApp = apps.first(where: \.isDefault) {
                Button(L10n.text("%@（預設）", defaultApp.name)) {
                    browser.openItems(items, with: defaultApp.url)
                }
                if apps.count > 1 { Divider() }
            }
            ForEach(apps.filter { !$0.isDefault }) { app in
                Button(app.name) {
                    browser.openItems(items, with: app.url)
                }
            }
            if !apps.isEmpty { Divider() }
            Button(L10n.text("其他…")) {
                browser.chooseApplicationToOpen(items)
            }
        }
    }

    private var tagsMenu: some View {
        let info = browser.availableTags(for: items)
        return Menu(L10n.text("標籤")) {
            ForEach(info.tags) { tag in
                Button {
                    browser.toggleTag(tag, on: items)
                } label: {
                    let mark: TagSelectionMark = if info.common.contains(tag.name) {
                        .selected
                    } else if info.partial.contains(tag.name) {
                        .partial
                    } else {
                        .none
                    }
                    TagMenuLabel(name: tag.name, color: tag.color, mark: mark)
                }
            }
            if !info.tags.isEmpty {
                Divider()
            }
            Button(L10n.text("新增標籤…")) {
                browser.beginEditing(.createTag(items))
            }
            if info.hasAny {
                Button(L10n.text("清除標籤"), role: .destructive) {
                    browser.clearTags(on: items)
                }
            }
        }
        .disabled(browser.isUpdatingFiles)
    }
}

struct FileNameEditor: View {
    @Bindable var browser: FileBrowser
    let request: BrowserEdit
    let textSize: CGFloat
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 9) {
            Text(request.title)
                .font(.system(size: textSize, weight: .semibold))
            if request.showsTagColorPicker {
                TagColorPalettePicker(selection: $browser.editTagColor, dotSize: max(11, textSize - 1))
            }
            TextField(request.placeholder, text: $browser.editText)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(browser.commitEditing)
            Button(L10n.text("取消"), role: .cancel, action: browser.cancelEditing)
            Button(L10n.text("確定"), action: browser.commitEditing)
                .buttonStyle(.borderedProminent)
        }
        .font(.system(size: textSize))
        .controlSize(.small)
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(.primary.opacity(0.045))
        .onAppear { focused = true }
    }
}
