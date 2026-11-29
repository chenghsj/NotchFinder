import SwiftUI

struct BrowserTabStrip: View {
    let tabs: BrowserTabs
    let height: CGFloat
    let iconSize: CGFloat
    let textSize: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredTab: UUID?

    private var inset: CGFloat { 2 }
    private var tabHeight: CGFloat { max(16, height - 2 * inset) }
    private var dividerHeight: CGFloat { max(12, tabHeight - 8) }
    private var closeSize: CGFloat { max(14, tabHeight - 8) }

    static func showsDivider(after index: Int, in items: [BrowserTabs.Tab], activeID: UUID) -> Bool {
        guard index >= 0, index + 1 < items.count else { return false }
        return items[index].id != activeID && items[index + 1].id != activeID
    }

    var body: some View {
        GeometryReader { geometry in
            let availableWidth = geometry.size.width - 2 * inset
            let tabWidth = max(84, availableWidth / CGFloat(tabs.items.count))
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(Array(tabs.items.enumerated()), id: \.element.id) { index, tab in
                            tabView(tab)
                                .frame(width: tabWidth, height: tabHeight)
                                .overlay(alignment: .trailing) {
                                    if Self.showsDivider(after: index, in: tabs.items, activeID: tabs.active.id) {
                                        Rectangle()
                                            .fill(Color(nsColor: .separatorColor))
                                            .frame(width: 1, height: dividerHeight)
                                            .allowsHitTesting(false)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .id(tab.id)
                        }
                    }
                    .padding(inset)
                }
                .scrollIndicators(.hidden)
                .onChange(of: tabs.active.id, initial: true) { _, id in
                    reader.scrollTo(id, anchor: .center)
                }
            }
        }
        .frame(height: height)
        .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.07), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.08 : 0.045), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .clipShape(.capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("分頁"))
    }

    private func tabView(_ tab: BrowserTabs.Tab) -> some View {
        let isActive = tab.id == tabs.active.id
        let isHovered = hoveredTab == tab.id
        return ZStack(alignment: .leading) {
            Button {
                tabs.select(tab.id)
            } label: {
                Text(tab.browser.title)
                    .font(.system(size: textSize, weight: isActive ? .medium : .regular))
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, closeSize + 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isActive ? .isSelected : [])
            .accessibilityAction(named: L10n.text("關閉分頁")) { tabs.close(tab.id) }
            .help(tab.browser.isBrowsingFolder ? tab.browser.directory.path : tab.browser.title)

            Button(L10n.text("關閉「%@」分頁", String(describing: tab.browser.title)), systemImage: "xmark") { tabs.close(tab.id) }
                .labelStyle(.iconOnly)
                .font(.system(size: max(9, iconSize * 0.72), weight: .semibold))
                .frame(width: closeSize, height: closeSize)
                .buttonStyle(.borderless)
                .padding(.leading, 5)
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .accessibilityHidden(!isHovered)
        }
        .background {
            if isActive {
                Capsule()
                    .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.white)
                    .overlay {
                        if colorScheme == .dark {
                            Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                        }
                    }
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.04), radius: colorScheme == .dark ? 1 : 0.75, y: 0.5)
            }
        }
        .onHover { hovering in
            if hovering { hoveredTab = tab.id }
            else if isHovered { hoveredTab = nil }
        }
    }
}
