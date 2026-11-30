import AppKit
import SwiftUI

struct SidebarPreferencesView: View {
    @Bindable var settings: NotchSettings
    let browser: FileBrowser
    private var locations: SidebarLocations { browser.sidebar }
    @State private var newTagName = ""
    @State private var newTagColor: FinderTagColor = .red
    @State private var tagError: String?

    var body: some View {
        @Bindable var locations = browser.sidebar
        Form {
            Section {
                Toggle(isOn: $locations.showsRecents) {
                    Label(L10n.text("最近項目"), systemImage: "clock")
                }
                .toggleStyle(.checkbox)
            }
            Section(L10n.text("喜好項目")) {
                ForEach(locations.builtInFavorites, content: locationToggle)
            }
            Section(L10n.text("位置")) {
                ForEach(locations.locationItems, content: locationToggle)
                ForEach(SidebarVolumeKind.allCases, id: \.self) { kind in
                    Toggle(isOn: Binding(
                        get: { locations.isVisible(kind) },
                        set: { locations.setVisible($0, for: kind) }
                    )) {
                        Label(kind.title, systemImage: kind.symbol)
                    }
                    .toggleStyle(.checkbox)
                }
            }
            Section(L10n.text("標籤")) {
                Toggle(isOn: $locations.showsTags) {
                    Label(L10n.text("顯示 Finder 標籤"), systemImage: "tag")
                }
                .toggleStyle(.checkbox)

                ForEach(locations.allTags) { tag in
                    tagRow(tag)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        TagColorPalettePicker(selection: $newTagColor, dotSize: 12)
                        TextField(L10n.text("新增標籤…"), text: $newTagName)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(addTag)
                        Button(L10n.text("新增"), action: addTag)
                            .disabled(newTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .disabled(browser.isUpdatingFiles)
                    if let tagError {
                        Text(tagError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.top, 2)
            }
            Section(L10n.text("工具")) {
                Toggle(isOn: $settings.showsClipboardInSidebar) {
                    Label(L10n.text("剪貼簿"), systemImage: "clipboard")
                }
                .toggleStyle(.checkbox)
            }
        }
        .formStyle(.grouped)
    }

    private func tagRow(_ tag: FileTag) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { locations.isTagVisible(tag.name) },
                set: { locations.setTagVisible($0, for: tag.name) }
            )) {
                HStack(spacing: 7) {
                    TagColorDot(color: tag.color, size: max(10, settings.interfaceSize.panelIcon - 4))
                    Text(tag.name)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!locations.showsTags)

            Spacer(minLength: 8)

            Menu {
                Menu(L10n.text("標籤顏色")) {
                    TagColorMenuButtons(selected: tag.color) { option in
                        locations.setTagColor(option, for: tag.name)
                    }
                }
                Divider()
                Button(L10n.text("刪除標籤"), role: .destructive) {
                    locations.deleteTag(tag.name)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(L10n.text("設定標籤"))
            .disabled(browser.isUpdatingFiles)
        }
    }

    private func addTag() {
        guard !browser.isUpdatingFiles else { return }
        tagError = nil
        do {
            _ = try locations.upsertTag(named: newTagName, color: newTagColor)
            if !locations.showsTags { locations.showsTags = true }
            newTagName = ""
        } catch {
            tagError = error.localizedDescription
        }
    }

    private func locationToggle(_ location: BrowserLocation) -> some View {
        Toggle(isOn: Binding(
            get: { locations.isVisible(location) },
            set: { locations.setVisible($0, for: location) }
        )) {
            Label {
                Text(location.name)
            } icon: {
                SidebarLocationIcon(location: location, size: settings.interfaceSize.panelIcon)
            }
        }
        .toggleStyle(.checkbox)
    }
}

struct SidebarLocationIcon: View {
    private static let applicationsImage: NSImage? = {
        let coreTypes = Bundle(path: "/System/Library/CoreServices/CoreTypes.bundle")
        guard let url = coreTypes?.url(forResource: "SidebarApplicationsFolder", withExtension: "icns"),
              let image = NSImage(contentsOf: url) else { return nil }
        // The 18-pixel representation can render distorted when drawn as a template.
        let bitmap = image.representations.compactMap { $0 as? NSBitmapImageRep }
            .max { $0.pixelsWide < $1.pixelsWide }
        guard let bitmap, let cgImage = bitmap.cgImage else { return image }
        return NSImage(cgImage: cgImage, size: bitmap.size)
    }()

    let location: BrowserLocation
    let size: CGFloat

    var body: some View {
        if location.url.path == DiskImageInstall.applicationsDirectory.path,
           let image = Self.applicationsImage {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Image(systemName: location.symbol)
                .font(.system(size: size))
        }
    }
}
