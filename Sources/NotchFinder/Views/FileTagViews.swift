import SwiftUI

struct TagColorDot: View {
    let color: FinderTagColor
    var size: CGFloat = 10

    var body: some View {
        Circle()
            .fill(color == .none ? Color.clear : color.swiftUIColor)
            .overlay {
                Circle()
                    .strokeBorder(
                        color == .none ? Color.secondary.opacity(0.65) : Color.primary.opacity(0.14),
                        lineWidth: color == .none ? 1.2 : 0.6
                    )
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct FileTagDots: View {
    let tags: [FileTag]
    var size: CGFloat = 9

    var body: some View {
        if !tags.isEmpty {
            let visible = Array(tags.prefix(3))
            let overlap = max(2, round(size * 0.32))
            HStack(spacing: -overlap) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, tag in
                    Circle()
                        .fill(tag.color == .none ? Color.secondary.opacity(0.35) : tag.color.swiftUIColor)
                        .overlay {
                            Circle()
                                .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1)
                        }
                        .frame(width: size, height: size)
                        .zIndex(Double(visible.count - index))
                }
            }
            .help(tags.map(\.name).joined(separator: "、"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.text("標籤"))
            .accessibilityValue(tags.map(\.name).joined(separator: ", "))
        }
    }
}

struct TagColorPalettePicker: View {
    @Binding var selection: FinderTagColor
    var dotSize: CGFloat = 14

    var body: some View {
        HStack(spacing: 5) {
            ForEach(FinderTagColor.paletteOrder, id: \.self) { option in
                let isSelected = selection == option
                Button {
                    selection = option
                } label: {
                    TagColorDot(color: option, size: dotSize)
                        .padding(2)
                        .overlay {
                            if isSelected {
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.75), lineWidth: 1.5)
                            }
                        }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .help(option.title)
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

enum TagSelectionMark {
    case none, partial, selected

    var prefix: String {
        switch self {
        case .none: ""
        case .partial: "– "
        case .selected: "✓ "
        }
    }
}

struct TagMenuLabel: View {
    let name: String
    let color: FinderTagColor
    var mark: TagSelectionMark = .none

    var body: some View {
        Label {
            Text(mark.prefix + name)
        } icon: {
            Image(nsImage: color.menuImage())
        }
    }
}

/// Show tags from the listing immediately, then confirm the captured selection against disk.
struct FileTagSelectionReader<Content: View>: View {
    let browser: FileBrowser
    let targets: [URL]
    let listed: [FileEntry]
    @ViewBuilder let content: (FileBrowser.TagSelection) -> Content

    private struct Request: Equatable {
        let targets: [URL]
        let catalog: [FileTag]
        let contentsReadGeneration: UInt64
    }

    @State private var verified: (request: Request, selection: FileBrowser.TagSelection)?

    var body: some View {
        let catalog = browser.sidebar.allTags
        let request = Request(targets: targets, catalog: catalog, contentsReadGeneration: browser.contentsReadGeneration)
        let selection: FileBrowser.TagSelection
        if let verified, verified.request == request {
            selection = verified.selection
        } else {
            var groups = listed.map(\.tags)
            // A target without a row (such as the inspected folder itself) has no known common tags yet.
            if listed.count < targets.count { groups.append([]) }
            selection = FileBrowser.TagSelection(tagsByItem: groups, catalog: catalog)
        }
        return content(selection)
            .task(id: request) {
                guard let selection = try? await FileBrowser.TagSelection.read(for: targets, catalog: catalog),
                      !Task.isCancelled else { return }
                verified = (request, selection)
            }
    }
}

struct FileTagToggleButtons: View {
    let selection: FileBrowser.TagSelection
    let toggle: (FileTag) -> Void

    var body: some View {
        ForEach(selection.menu) { tag in
            Button { toggle(tag) } label: {
                let mark: TagSelectionMark = if selection.common.contains(tag.name) {
                    .selected
                } else if selection.any.contains(tag.name) {
                    .partial
                } else {
                    .none
                }
                TagMenuLabel(name: tag.name, color: tag.color, mark: mark)
            }
        }
    }
}

struct TagColorMenuButtons: View {
    var selected: FinderTagColor? = nil
    let select: (FinderTagColor) -> Void

    var body: some View {
        ForEach(FinderTagColor.paletteOrder, id: \.self) { option in
            Button {
                select(option)
            } label: {
                TagMenuLabel(name: option.title, color: option, mark: selected == option ? .selected : .none)
            }
        }
    }
}
