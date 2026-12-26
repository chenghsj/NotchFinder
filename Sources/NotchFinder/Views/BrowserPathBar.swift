import AppKit
import SwiftUI

struct BrowserPathBar: View {
    private static let folderIcon = NSWorkspace.shared.icon(for: .folder)
    private static let volumeIcon = NSWorkspace.shared.icon(forFile: "/")

    let tabs: BrowserTabs
    let settings: NotchSettings
    let panelIconSize: CGFloat
    let panelTextSize: CGFloat
    let confirmEmptyTrash: () -> Void

    private var browser: FileBrowser { tabs.active.browser }

    var body: some View {
        HStack(spacing: 7) {
            Group {
                if let search = browser.destination.spotlightSearch {
                    switch search {
                    case .name:
                        // A name search runs inside a folder, which shows its path instead.
                        EmptyView()
                    case .recents:
                        Label(browser.title, systemImage: "clock")
                            .font(settings.panelFont(size: panelTextSize - 1))
                            .foregroundStyle(.secondary)
                    case .tag(let tagName):
                        HStack(spacing: 6) {
                            TagColorDot(color: browser.sidebar.tag(named: tagName).color, size: max(9, panelIconSize - 5))
                            Text(browser.title)
                                .font(settings.panelFont(size: panelTextSize - 1))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } else {
                    breadcrumbTrail(browser.breadcrumbs)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if browser.showsTrash {
                Button(L10n.text("清空垃圾桶…"), action: confirmEmptyTrash)
                    .controlSize(.small)
                    .disabled(browser.isUpdatingFiles)
            }
            Button(L10n.text("上一層"), systemImage: "arrow.up", action: tabs.goUp)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.system(size: panelIconSize - 2, weight: .medium))
                .foregroundStyle(.secondary)
                .help(L10n.text("上一層"))
                .disabled(!browser.canGoUp)
        }
        .padding(.horizontal, 12)
        .frame(height: 24)
    }

    private func breadcrumbTrail(_ breadcrumbs: [URL]) -> some View {
        let parents = breadcrumbs.dropLast()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                ForEach(parents, id: \.self) { folder in
                    Button {
                        tabs.navigate(to: folder)
                    } label: {
                        breadcrumb(for: folder)
                    }
                    .buttonStyle(.plain)
                    .help(folder.path)
                    breadcrumbSeparator
                }
                currentBreadcrumb
            }
            .fixedSize(horizontal: true, vertical: false)

            HStack(spacing: 5) {
                if !parents.isEmpty {
                    Menu {
                        ForEach(parents.reversed(), id: \.self) { folder in
                            Button(browser.name(for: folder)) { tabs.navigate(to: folder) }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: panelIconSize - 2))
                            .frame(width: 17, height: 17)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(L10n.text("上層資料夾"))
                    .help(L10n.text("上層資料夾"))
                    breadcrumbSeparator
                }
                currentBreadcrumb
            }
        }
        .font(settings.panelFont(size: panelTextSize - 1))
        .foregroundStyle(.secondary)
        .frame(height: 19)
    }

    private var currentBreadcrumb: some View {
        breadcrumb(for: browser.directory)
            .help(browser.directory.path)
    }

    private func breadcrumb(for folder: URL) -> some View {
        let icon: NSImage
        if folder.path == "/" {
            icon = Self.volumeIcon
        } else if let tagColor = FinderTags.folderColor(for: folder, fallbackColors: browser.sidebar.tagColorsByName) {
            icon = FileIconCache.synchronousIcon(for: folder, color: tagColor)
        } else {
            icon = Self.folderIcon
        }
        return Label {
            Text(browser.name(for: folder))
        } icon: {
            Image(nsImage: icon)
                .renderingMode(.original)
                .resizable()
                .scaledToFit()
                .frame(width: panelIconSize, height: panelIconSize)
                .accessibilityHidden(true)
        }
        .lineLimit(1)
        .truncationMode(.middle)
    }

    private var breadcrumbSeparator: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: panelIconSize - 6))
            .accessibilityHidden(true)
    }
}
