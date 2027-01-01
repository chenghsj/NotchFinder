import Foundation

struct FileListing: Equatable {
    struct Column: Identifiable, Equatable {
        let id: URL?
        let entries: [FileEntry]
        let isLoading: Bool
        let isActive: Bool
        let index: Int
        let revealedFolder: URL?
        private let build: Int

        @MainActor
        init?(folder: URL?, browser: FileBrowser, order: ([FileEntry]) -> [FileEntry] = { $0 }) {
            guard !browser.isAwaitingMatches else { return nil }
            if let folder {
                guard let folderIndex = browser.columnPath.firstIndex(of: folder) else { return nil }
                index = folderIndex + 1
                entries = order(browser.expandedFolders[folder] ?? [])
                isLoading = browser.isLoadingContents(of: folder)
            } else {
                index = 0
                entries = order(browser.displayedEntries)
                isLoading = browser.isLoading
            }
            id = folder
            isActive = browser.activeColumn == folder
            revealedFolder = browser.columnPath.indices.contains(index) ? browser.columnPath[index] : nil
            build = FileListing.nextBuild()
        }

        static func == (first: Self, second: Self) -> Bool { first.build == second.build }

        func selected(from ids: Set<URL>) -> Set<URL> {
            isActive ? matchingIDs(ids) : []
        }

        func matchingIDs(_ ids: Set<URL>) -> Set<URL> {
            FileListing.matchingIDs(ids, in: entries)
        }
    }

    struct Outline {
        let expanded: Set<URL>
        let childrenByFolder: [URL: [FileEntry]]
        let overlappingRoots: Bool

        /// Spotlight can return both a folder and an item visible inside that folder. Keeps only the folder.
        func topLevel(of roots: [FileEntry]) -> [FileEntry] {
            guard overlappingRoots, !expanded.isEmpty else { return roots }
            var nested: Set<URL> = []
            func collectChildren(of folder: URL) {
                guard expanded.contains(folder), let children = childrenByFolder[folder] else { return }
                for child in children where nested.insert(child.id).inserted {
                    if child.canExpand { collectChildren(of: child.id) }
                }
            }
            for root in roots where root.canExpand { collectChildren(of: root.id) }
            return roots.filter { !nested.contains($0.id) }
        }

        func rows(from roots: [FileEntry], orderChildren: ([FileEntry]) -> [FileEntry] = { $0 },
                  record: (URL, Int, Int) -> Void = { _, _, _ in }) -> [FileEntry] {
            guard !expanded.isEmpty else { return roots }
            var result: [FileEntry] = []
            func append(_ entries: [FileEntry], depth: Int) {
                for entry in entries {
                    result.append(entry)
                    let index = result.count
                    if entry.canExpand, expanded.contains(entry.url), let children = childrenByFolder[entry.url] {
                        append(orderChildren(children), depth: depth + 1)
                    }
                    record(entry.id, depth, result.count - index)
                }
            }
            append(topLevel(of: roots), depth: 0)
            return result
        }
    }

    let displayMode: FileDisplayMode
    let entries: [FileEntry]
    let groups: [FileDateGroup]?
    let columns: [Column]
    private var depths: [URL: Int] = [:]
    private var descendantCounts: [URL: Int] = [:]
    private let build: Int

    /// Numbers each listing and column as it is built. SwiftUI compares the views that hold one on every
    /// update, and comparing this number spares it from comparing every row.
    @MainActor private static var builds = 0

    @MainActor
    private static func nextBuild() -> Int {
        builds += 1
        return builds
    }

    static func == (first: Self, second: Self) -> Bool { first.build == second.build }

    @MainActor
    init(browser: FileBrowser, settings: NotchSettings, inDisplayOrder: Bool = true) {
        build = Self.nextBuild()
        displayMode = browser.displayMode
        if browser.isAwaitingMatches {
            entries = []
            groups = nil
            columns = []
            return
        }
        let sortOrder = browser.tableSortOrder
        let preferred = settings.fileSort
        let foldersFirst = settings.foldersFirst

        func ordered(_ entries: [FileEntry]) -> [FileEntry] {
            // Membership checks on clicks use the same rows without sorting or date grouping.
            guard inDisplayOrder, entries.count > 1 else { return entries }
            // Folder reads already supply localized names; Recents starts in last-opened order.
            if sortOrder.isEmpty, preferred == .name, foldersFirst || browser.showsRecentItems { return entries }
            let result: [FileEntry]
            if sortOrder.count > 1 {
                result = entries.sorted(using: sortOrder)
            } else if let primary = sortOrder.first {
                result = Self.sorted(entries, by: primary)
            } else {
                let comparator: KeyPathComparator<FileEntry> = switch preferred {
                case .name: KeyPathComparator(\.name, comparator: .localizedStandard)
                case .kind: KeyPathComparator(\.kind, comparator: .localizedStandard)
                case .size: KeyPathComparator(\.fileSize, order: .reverse)
                case .modified: KeyPathComparator(\.modified, order: .reverse)
                }
                result = Self.sorted(entries, by: comparator)
            }
            guard foldersFirst, result.contains(where: \.isFolder) else { return result }
            var partitioned: [FileEntry] = []
            partitioned.reserveCapacity(result.count)
            for entry in result where entry.isFolder { partitioned.append(entry) }
            for entry in result where !entry.isFolder { partitioned.append(entry) }
            return partitioned
        }

        switch displayMode {
        case .icons, .gallery:
            columns = []
            groups = nil
            entries = ordered(browser.displayedEntries)
        case .columns:
            let folders: [URL?] = [nil] + browser.columnPath.map(Optional.some)
            columns = folders.compactMap { Column(folder: $0, browser: browser, order: ordered) }
            groups = nil
            let visible = columns.flatMap(\.entries)
            if browser.outline.overlappingRoots, columns.count > 1 {
                var seen: Set<URL> = []
                entries = visible.filter { seen.insert($0.id).inserted }
            } else {
                entries = visible
            }
        case .list:
            let roots = ordered(browser.displayedEntries)
            columns = []
            let outline = browser.outline
            var depths: [URL: Int] = [:]
            var counts: [URL: Int] = [:]
            func rows(_ roots: [FileEntry]) -> [FileEntry] {
                outline.rows(from: roots, orderChildren: ordered) { url, depth, descendants in
                    if inDisplayOrder {
                        if depth > 0 { depths[url] = depth }
                        if descendants > 0 { counts[url] = descendants }
                    }
                }
            }
            if inDisplayOrder && browser.groupsFilesByAddedDate {
                // A folder and an item inside it can fall into different groups.
                let dateGroups = FileDateGroup.byDateAdded(outline.topLevel(of: roots)).map {
                    FileDateGroup(title: $0.title, entries: rows($0.entries))
                }
                groups = dateGroups
                entries = dateGroups.flatMap(\.entries)
            } else {
                groups = nil
                entries = rows(roots)
            }
            self.depths = depths
            descendantCounts = counts
        }
    }

    private static func sorted(_ entries: [FileEntry], by comparator: KeyPathComparator<FileEntry>) -> [FileEntry] {
        let order = comparator.order
        if comparator == KeyPathComparator(\FileEntry.fileSize, order: order) {
            return entries.sorted { order == .forward ? $0.fileSize < $1.fileSize : $0.fileSize > $1.fileSize }
        }
        if comparator.keyPath == \FileEntry.kind {
            // Compare each distinct type instead of repeatedly localizing the same
            // descriptions. Preserve the original interleaving for comparator ties.
            let groups = Dictionary(grouping: entries, by: \.kind).values.sorted {
                comparator.compare($0[0], $1[0]) == .orderedAscending
            }
            if !zip(groups, groups.dropFirst()).contains(where: { comparator.compare($0[0], $1[0]) == .orderedSame }) {
                return groups.flatMap { $0 }
            }
        }
        for date in [\FileEntry.modified, \.added, \.lastUsed] where comparator == KeyPathComparator(date, order: order) {
            // Sort small keys rather than moving whole entries on every comparison.
            let dates = entries.map { $0[keyPath: date] }
            return dates.indices.sorted { order == .forward ? dates[$0] < dates[$1] : dates[$0] > dates[$1] }
                .map { entries[$0] }
        }
        return entries.sorted(using: comparator)
    }

    func depth(of item: URL) -> Int { depths[item, default: 0] }

    func descendantCount(of folder: URL) -> Int { descendantCounts[folder, default: 0] }

    func visibleSelection(_ ids: Set<URL>) -> Set<URL> {
        if displayMode == .columns {
            return columns.first(where: \.isActive)?.matchingIDs(ids) ?? []
        }
        return Self.matchingIDs(ids, in: entries)
    }

    private static func matchingIDs(_ ids: Set<URL>, in entries: [FileEntry]) -> Set<URL> {
        guard !ids.isEmpty else { return [] }
        var result: Set<URL> = []
        for entry in entries where ids.contains(entry.id) {
            result.insert(entry.id)
            if result.count == ids.count { break }
        }
        return result
    }

    var selectableIDs: Set<URL> {
        if displayMode == .columns {
            return Set(columns.first(where: \.isActive)?.entries.map(\.id) ?? [])
        }
        return visibleIDs
    }

    var visibleIDs: Set<URL> { Set(entries.map(\.url)) }

    func entries(in column: URL?) -> [FileEntry] {
        columns.first { $0.id == column }?.entries ?? []
    }

    func selected(_ ids: Set<URL>) -> [FileEntry] {
        guard !ids.isEmpty else { return [] }
        return entries.filter { ids.contains($0.url) }
    }
}
