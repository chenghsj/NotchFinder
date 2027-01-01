import AppKit
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class FileBrowser {
    enum Destination: Hashable, Sendable {
        case folder(URL), recentItems, tag(String)

        var preferenceKey: String {
            switch self {
            case .folder(let folder): "folder:\(FileBrowser.canonicalFolderPath(folder))"
            case .recentItems: "recents"
            case .tag(let name): "tag:\(name)"
            }
        }

        var spotlightSearch: SpotlightFileSearch.Scope? {
            switch self {
            case .folder: nil
            case .recentItems: .recents
            case .tag(let name): .tag(name)
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.folder(let first), .folder(let second)):
                FileBrowser.canonicalFolderPath(first) == FileBrowser.canonicalFolderPath(second)
            case (.recentItems, .recentItems):
                true
            case (.tag(let first), .tag(let second)):
                first == second
            default:
                false
            }
        }

        func hash(into hasher: inout Hasher) {
            switch self {
            case .folder(let folder):
                hasher.combine(0)
                hasher.combine(FileBrowser.canonicalFolderPath(folder))
            case .recentItems:
                hasher.combine(1)
            case .tag(let name):
                hasher.combine(2)
                hasher.combine(name)
            }
        }
    }

    nonisolated static func canonicalFolderPath(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    nonisolated static func canonicalFolderURL(_ url: URL) -> URL {
        URL(fileURLWithPath: canonicalFolderPath(url), isDirectory: true)
    }

    struct InfoRequest: Identifiable, Equatable, Sendable {
        let id = UUID()
        let urls: [URL]
    }

    struct CompatibleApplication: Identifiable, Equatable, Sendable {
        let url: URL
        let name: String
        let isDefault: Bool
        var id: URL { url }
    }

    private struct ListingCacheKey: Equatable {
        let revision: UInt64
        let displayMode: FileDisplayMode
        let fileSort: FileSort
        let foldersFirst: Bool
        let groupingDay: Date?
        let isLoading: Bool
        let loadingFolders: Set<URL>
        let locale: Locale
    }

    private static let downloadsPath = URL.downloadsDirectory.standardizedFileURL.path

    let sidebar: SidebarLocations
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let settings: NotchSettings
    @ObservationIgnored let fileHistory: FileOperationHistory
    private(set) var destination: Destination { didSet { listingRevision &+= 1 } }
    private(set) var displayMode: FileDisplayMode
    @ObservationIgnored private var installedApplicationsFolder: URL?
    @ObservationIgnored private var extractedItemsFolder: URL?
    @ObservationIgnored private var pendingExtractedSelectionPaths: Set<String> = []
    @ObservationIgnored private var activeExtractedSelection: Set<URL> = []
    @ObservationIgnored var defaultApplicationBundleIdentifier: @Sendable (URL) -> String? =
        ArchiveExtraction.defaultApplicationBundleIdentifier(for:)
    @ObservationIgnored var openExternalURL: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    @ObservationIgnored var trashLocation: FileTrash = .current
    private var lastFolder: URL
    private(set) var entries: [FileEntry] = [] { didSet { updateFilter() } }
    private(set) var expandedFolders: [URL: [FileEntry]] = [:] { didSet { listingRevision &+= 1 } }
    private var inlineExpansions: Set<URL> = [] { didSet { listingRevision &+= 1 } }
    private(set) var inlineCollapseChange = 0
    private(set) var columnPath: [URL] = [] { didSet { listingRevision &+= 1 } }
    private(set) var activeColumn: URL? { didSet { listingRevision &+= 1 } }
    private(set) var isLoading = false
    private(set) var readError: String?
    private var localError: String?
    private(set) var openError: String? {
        get { localError ?? (showsTrash ? fileHistory.trashFailure?.message : nil) }
        set { localError = newValue }
    }
    var trashProgress: FileOperationHistory.TrashProgress? { fileHistory.trashProgress }
    var trashRecovery: TrashRemovalRequest? { fileHistory.trashFailure?.request }
    private(set) var fileIconsEnabled = false
    private(set) var showsHidden: Bool
    private(set) var editing: BrowserEdit?
    private(set) var editGeneration = 0
    private(set) var initialEditSelection: NSRange?
    private(set) var contentsReadGeneration: UInt64 = 0
    /// Bumped when a selection made without the pointer should be scrolled into view.
    private(set) var selectionRevealGeneration = 0
    @ObservationIgnored var iconGridColumns = 1
    var inspectedItems: InfoRequest?
    var isUpdatingFiles: Bool { fileHistory.isRunning }
    @ObservationIgnored var onDirectoryChange: (() -> Void)?
    @ObservationIgnored var onPreview: (([FileEntry]) -> Void)?
    @ObservationIgnored var onOpenInNewTab: ((URL) -> Void)?
    @ObservationIgnored var onAddToShelf: (([URL]) -> Void)?
    @ObservationIgnored var onConfirmDeletion: ((FileBrowser, TrashRemovalRequest.Selection, [TrashRemovalRequest]) -> Void)?
    private var selectedURLs: Set<URL> = []
    private(set) var selection: Set<URL> {
        get { isAwaitingMatches ? [] : selectedURLs }
        set { selectedURLs = newValue }
    }

    /// The matches for the current search are being worked out. After a refresh, the earlier ones stay until then.
    private(set) var isFiltering = false
    /// Nothing can be listed yet for the current search.
    var isAwaitingMatches: Bool { isFiltering && filteredSearch == nil }
    private var filteredEntries: [FileEntry]?
    /// The search that `filteredEntries` answers.
    private var filteredSearch: (query: String, destination: Destination)?
    @ObservationIgnored private var filterTask: Task<Void, Never>?
    @ObservationIgnored private(set) lazy var search = PanelSearch { [weak self] in
        self?.filterDidChange()
    }
    var filter: String {
        get { search.query }
        set { search.query = newValue }
    }
    var editText = ""
    var editTagColor: FinderTagColor = .red
    private var tableSort: (preferred: FileSort, grouped: Bool, order: [KeyPathComparator<FileEntry>])? {
        didSet { listingRevision &+= 1 }
    }
    private var listingRevision: UInt64 = 0
    @ObservationIgnored private var cachedListing: (key: ListingCacheKey, value: FileListing, selectableIDs: Set<URL>?)?
    @ObservationIgnored var recentCompatibleApplications: (urls: [URL], expires: ContinuousClock.Instant, apps: [CompatibleApplication])?
    @ObservationIgnored private(set) var openGeneration: UInt64 = 0

    private var backHistory: [Destination] = []
    private var forwardHistory: [Destination] = []
    @ObservationIgnored let contentSource: BrowserContentRefresh.Source
    @ObservationIgnored private lazy var contentRefresh = BrowserContentRefresh(
        destination: destination, includeHidden: showsHidden, source: contentSource,
        fileHistory: fileHistory
    ) { [weak self] change in
        self?.applyContentChange(change)
    }

    init(initialDirectory: URL? = nil, initialSearch: SpotlightFileSearch.Scope? = nil, sidebar: SidebarLocations? = nil, settings: NotchSettings,
         contentSource: BrowserContentRefresh.Source = .live, fileHistory: FileOperationHistory = FileOperationHistory()) {
        let defaults = settings.defaults
        self.sidebar = sidebar ?? SidebarLocations(defaults: defaults)
        self.defaults = defaults
        self.settings = settings
        self.contentSource = contentSource
        self.fileHistory = fileHistory
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser.standardizedFileURL
        let folder = Self.canonicalFolderURL(initialDirectory ?? home)
        let initial: Destination = switch initialSearch {
        case .recents: .recentItems
        case .tag(let name): .tag(name)
        case .name, nil: .folder(folder)
        }
        destination = initial
        displayMode = settings.displayMode(for: initial)
        lastFolder = folder
        showsHidden = settings.showsHiddenItems
        self.sidebar.tagEdits.register(self)
    }

    var directory: URL { lastFolder }
    var isBrowsingFolder: Bool { destination.spotlightSearch == nil }
    var showsRecentItems: Bool { destination == .recentItems }
    var showsTrash: Bool { isBrowsingFolder && directory.path == sidebar.trashDirectory?.path }

    var title: String {
        if showsRecentItems { return L10n.text("最近項目") }
        if case .tag(let name) = destination { return name }
        if let location = sidebar.items.first(where: { $0.url == directory }) { return location.name }
        return name(for: directory)
    }

    var canGoBack: Bool { !backHistory.isEmpty }
    var canGoForward: Bool { !forwardHistory.isEmpty }
    var canGoUp: Bool { isBrowsingFolder && directory.path != "/" }
    var canPinFolder: Bool { isBrowsingFolder && sidebar.canFavorite(directory) }
    var isPinned: Bool { isBrowsingFolder && sidebar.isFavorite(directory) }

    var breadcrumbs: [URL] {
        var path = directory
        var chain = [path]
        while path.path != "/" {
            path = path.deletingLastPathComponent()
            chain.append(path)
        }
        return chain.reversed()
    }

    /// Matches from folders below the current one, shown after the current folder's own matches.
    private var subfolderMatches: [FileEntry] = [] {
        didSet {
            guard case .folder(let folder) = destination else { return subfolderLocations = [:] }
            subfolderLocations = subfolderMatches.reduce(into: [:]) {
                $0[$1.id] = Self.relativeLocation(of: $1.url, in: folder)
            }
        }
    }
    private var subfolderLocations: [FileEntry.ID: String] = [:]

    /// Where a subfolder match is, relative to the current folder. Nil for the folder's own items.
    func subfolderLocation(of entry: FileEntry) -> String? { subfolderLocations[entry.id] }

    /// A tooltip that tells same-named subfolder matches apart.
    func tooltip(for entry: FileEntry) -> String {
        subfolderLocation(of: entry).map { "\(entry.name) — \($0)" } ?? entry.name
    }

    nonisolated static func relativeLocation(of url: URL, in folder: URL) -> String? {
        let root = canonicalFolderPath(folder)
        let parent = canonicalFolderPath(url.deletingLastPathComponent())
        guard parent != root else { return nil }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return parent.hasPrefix(prefix) ? String(parent.dropFirst(prefix.count)) : parent
    }
    @ObservationIgnored private var subfolderSearch: (query: String, folder: URL, hidden: Bool)?
    @ObservationIgnored private var subfolderTask: Task<Void, Never>?
    @ObservationIgnored private var isContentActive = false
    var searchesSubfolders: Bool { settings.searchesSubfolders }
    var terminalApp: String { settings.terminalApp }
    deinit {
        filterTask?.cancel()
        subfolderTask?.cancel()
    }

    var displayedEntries: [FileEntry] {
        guard let filteredEntries else { return entries }
        return subfolderMatches.isEmpty ? filteredEntries : filteredEntries + subfolderMatches
    }

    func setSearchesSubfolders(_ value: Bool) {
        guard settings.searchesSubfolders != value else { return }
        settings.searchesSubfolders = value
        filterDidChange()
    }

    private func updateSubfolderSearch(for query: String, refreshing: Bool = false) {
        guard !query.isEmpty, settings.searchesSubfolders, !showsTrash, case .folder(let folder) = destination else {
            subfolderTask?.cancel()
            subfolderTask = nil
            subfolderSearch = nil
            subfolderMatches = []
            return
        }
        // A refresh of the folder keeps the matches already found for the same search.
        let isRepeat = subfolderSearch.map { $0 == (query, folder, showsHidden) } ?? false
        guard !isRepeat || refreshing else { return }
        subfolderSearch = (query, folder, showsHidden)
        subfolderTask?.cancel()
        if !isRepeat { subfolderMatches = [] }
        let hidden = showsHidden
        let known = subfolderMatches
        subfolderTask = Task { [weak self, search = contentSource.searchNames] in
            if isRepeat {
                // Items just moved, renamed, or deleted leave the list before Spotlight answers.
                let present = await Self.existingEntries(in: known)
                guard !Task.isCancelled else { return }
                self?.applySubfolderMatches(present, in: folder)
            } else {
                // Wait for a pause in typing before asking Spotlight.
                try? await Task.sleep(for: .milliseconds(250))
            }
            for delay in Self.staleSearchDelays + [nil] {
                guard !Task.isCancelled, let found = try? await search(.name(query, in: folder), hidden) else { return }
                let present = await Self.existingEntries(in: found)
                guard !Task.isCancelled else { return }
                self?.applySubfolderMatches(present, in: folder)
                // A missing file means that the index has not caught up with a recent change yet.
                guard present.count < found.count, let delay else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    private nonisolated static let staleSearchDelays: [Duration?] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4)]

    private nonisolated static func existingEntries(in files: [FileEntry]) async -> [FileEntry] {
        guard !files.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            files.filter { file in
                var info = stat()
                return lstat(file.url.path, &info) == 0
            }
        }.value
    }

    private func applySubfolderMatches(_ found: [FileEntry], in folder: URL) {
        let parent = Self.canonicalFolderPath(folder)
        // The current folder's own items are already listed by the filter.
        let matches = found.filter { Self.canonicalFolderPath($0.url.deletingLastPathComponent()) != parent }
        guard subfolderMatches != matches else { return }
        subfolderMatches = matches
        listingRevision &+= 1
        if !selection.isEmpty { selectItems(selection) }
    }

    /// Searches again for the same text, keeping the current matches until the answer arrives.
    private func refreshSubfolderSearch() {
        guard let subfolderSearch else { return }
        updateSubfolderSearch(for: subfolderSearch.query, refreshing: true)
    }

    private func filterDidChange() {
        let wasFiltering = isFiltering
        updateFilter()
        pruneExpandedFolders()
        if wasFiltering && !isLoading { applyPendingExtractedSelection(fromRoot: false) }
    }

    private func updateFilter() {
        filterTask?.cancel()
        filterTask = nil
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        updateSubfolderSearch(for: query)
        guard !query.isEmpty else {
            filteredEntries = nil
            filteredSearch = nil
            isFiltering = false
            listingRevision &+= 1
            return
        }
        // Small folders can update within the same input event.
        guard entries.count > 512 else {
            filteredEntries = entries.filter { $0.matches(query) }
            filteredSearch = (query, destination)
            isFiltering = false
            listingRevision &+= 1
            return
        }
        isFiltering = true
        // Clearing the rows on every refresh would lose the scroll position and the selection.
        if filteredSearch.map({ $0 != (query, destination) }) ?? true {
            filteredEntries = []
            filteredSearch = nil
            listingRevision &+= 1
        }
        filterTask = Task.detached(priority: .userInitiated) { [weak self, entries] in
            var matches: [FileEntry] = []
            for entry in entries {
                guard !Task.isCancelled else { return }
                if entry.matches(query) { matches.append(entry) }
            }
            await self?.finishFiltering(matches, for: query)
        }
    }

    private func finishFiltering(_ matches: [FileEntry], for query: String) {
        guard !Task.isCancelled else { return }
        filterTask = nil
        if isAwaitingMatches || filteredEntries != matches {
            filteredEntries = matches
            filteredSearch = (query, destination)
            listingRevision &+= 1
        }
        isFiltering = false
        pruneExpandedFolders()
        if !isLoading { applyPendingExtractedSelection(fromRoot: false) }
    }

    private var listingCacheKey: ListingCacheKey {
        let currentMode = settings.displayMode(for: destination)
        return ListingCacheKey(
            revision: listingRevision,
            displayMode: currentMode,
            fileSort: settings.fileSort,
            foldersFirst: settings.foldersFirst,
            groupingDay: groupsFilesByAddedDate ? Calendar.current.startOfDay(for: .now) : nil,
            // Only columns store loading state in the listing. Other modes can
            // keep their sorted rows throughout an unchanged reload.
            isLoading: currentMode == .columns && isLoading,
            loadingFolders: currentMode == .columns ? contentRefresh.loadingFolders : [],
            locale: L10n.locale
        )
    }

    var listing: FileListing {
        let key = listingCacheKey
        if let cachedListing, cachedListing.key == key {
            return cachedListing.value
        }
        let computed = FileListing(browser: self, settings: settings)
        cachedListing = (key, computed, nil)
        return computed
    }

    func setDisplayMode(_ mode: FileDisplayMode) {
        settings.setDisplayMode(mode, for: destination)
        filePresentationDidChange()
    }

    func selectSort(_ sort: FileSort) {
        tableSort = nil
        if settings.fileSort != sort {
            settings.fileSort = sort
        } else {
            filePresentationDidChange()
        }
    }

    func filePresentationDidChange() {
        if let tableSort, tableSort.preferred != settings.fileSort || tableSort.grouped != groupsFilesByAddedDate {
            self.tableSort = nil
        }
        let mode = settings.displayMode(for: destination)
        guard displayMode != mode else { return }
        displayMode = mode
        if mode != .columns, !columnPath.isEmpty || activeColumn != nil {
            columnPath = []
            activeColumn = nil
            pruneExpandedFolders()
        } else if !selection.isEmpty {
            selectItems(selection)
        }
    }

    func selectItems(_ items: Set<URL>) {
        guard !isAwaitingMatches else { return }
        guard !items.isEmpty else {
            if !selection.isEmpty { selection = [] }
            return
        }
        let visibleItems: Set<URL>
        if let cached = cachedListing, cached.key == listingCacheKey {
            let ids = cached.selectableIDs ?? cached.value.selectableIDs
            if cached.selectableIDs == nil { cachedListing?.selectableIDs = ids }
            visibleItems = items.intersection(ids)
        } else {
            // Selection may precede the first render. Avoid sorting just to check membership.
            visibleItems = FileListing(browser: self, settings: settings, inDisplayOrder: false).visibleSelection(items)
        }
        if selection != visibleItems { selection = visibleItems }
    }

    func selectAll() {
        guard !isAwaitingMatches else { return }
        let listing = self.listing
        if listing.displayMode == .columns {
            selectColumnItems(Set(listing.entries(in: activeColumn).map(\.id)), in: activeColumn)
        } else {
            selection = listing.visibleIDs
        }
    }

    func moveGallerySelection(by offset: Int) -> Bool {
        guard displayMode == .gallery else { return false }
        let entries = listing.entries
        guard !entries.isEmpty else { return false }
        let current = entries.firstIndex { selection.contains($0.id) } ?? 0
        selection = [entries[min(entries.count - 1, max(0, current + offset))].id]
        return true
    }

    /// Moves the icon view's selection by one tile, as the arrow keys do in Finder.
    func moveIconSelection(columns: Int, rows: Int) -> Bool {
        guard displayMode == .icons else { return false }
        let entries = listing.entries
        guard !isAwaitingMatches, !entries.isEmpty else { return true }
        let backward = columns < 0 || rows < 0
        let selected = backward
            ? entries.firstIndex { selection.contains($0.id) }
            : entries.lastIndex { selection.contains($0.id) }
        var target = backward ? entries.count - 1 : 0
        if let selected {
            let width = max(1, iconGridColumns)
            target = selected + columns + rows * width
            if target >= entries.count, rows > 0, selected / width < (entries.count - 1) / width {
                // The last row is short. Land on its final tile.
                target = entries.count - 1
            }
            if !entries.indices.contains(target) { target = selected }
        }
        selection = [entries[target].id]
        selectionRevealGeneration &+= 1
        return true
    }

    var outline: FileListing.Outline {
        let overlappingRoots = if case .tag = destination { true } else { !subfolderMatches.isEmpty }
        return FileListing.Outline(expanded: inlineExpansions, childrenByFolder: expandedFolders, overlappingRoots: overlappingRoots)
    }

    func entries(matching items: Set<URL>) -> [FileEntry] {
        guard !items.isEmpty else { return [] }
        return listing.selected(items)
    }

    var groupsFilesByAddedDate: Bool {
        guard settings.groupsByAddedDate, case .folder(let folder) = destination else { return false }
        return showsTrash || folder.standardizedFileURL.path == Self.downloadsPath
    }

    var tableSortOrder: [KeyPathComparator<FileEntry>] {
        guard let tableSort, tableSort.preferred == settings.fileSort,
              tableSort.grouped == groupsFilesByAddedDate else { return [] }
        return tableSort.order
    }

    func setTableSortOrder(_ order: [KeyPathComparator<FileEntry>]) {
        tableSort = order.isEmpty ? nil : (settings.fileSort, groupsFilesByAddedDate, order)
    }

    func toggleExpansion(of folder: FileEntry, animateLayout: Bool = true) {
        guard folder.canExpand else { return }
        if inlineExpansions.remove(folder.url) != nil {
            if animateLayout { inlineCollapseChange += 1 }
            pruneExpandedFolders()
        } else {
            inlineExpansions.insert(folder.url)
            expand(folder.url)
        }
    }

    func isExpandedInList(_ folder: URL) -> Bool { inlineExpansions.contains(folder) }

    func isLoadingContents(of folder: URL) -> Bool { contentRefresh.loadingFolders.contains(folder) }

    func selectColumnItems(_ items: Set<URL>, in folder: URL?) {
        guard displayMode == .columns, let column = FileListing.Column(folder: folder, browser: self) else { return }
        let visibleItems = column.matchingIDs(items)
        let child = visibleItems.count == 1
            ? column.entries.first { $0.canExpand && visibleItems.contains($0.id) }?.url
            : nil
        activeColumn = folder
        selection = visibleItems
        let parentPath = columnPath.prefix(column.index)
        let path = Array(parentPath) + (child.map { [$0] } ?? [])
        guard columnPath != path else { return }
        columnPath = path
        pruneExpandedFolders()
        if let child { expand(child) }
    }

    private func expand(_ folder: URL) {
        guard expandedFolders[folder] == nil else { return }
        expandedFolders[folder] = []
        openError = nil
        contentRefresh.expand(folder)
    }

    func name(for url: URL) -> String {
        url.path == "/" ? L10n.text("根目錄") : url.lastPathComponent
    }

    func toggleFavorite() {
        if canPinFolder { sidebar.toggleFavorite(directory) }
    }

    func setShowsHidden(_ value: Bool) {
        applyShowsHidden(value)
        settings.showsHiddenItems = value
    }

    func applyShowsHidden(_ value: Bool) {
        guard showsHidden != value else { return }
        showsHidden = value
        defaults.set(value, forKey: "showsHiddenItems")
        contentRefresh.setIncludesHidden(value)
    }

    func navigate(to destination: URL) {
        navigate(to: .folder(Self.canonicalFolderURL(destination)))
    }

    func volumeDidUnmount(at volume: URL) {
        let root = Self.canonicalFolderPath(volume)
        guard root != "/" else { return }
        func belongsToVolume(_ folder: URL) -> Bool {
            let path = Self.canonicalFolderPath(folder)
            return path == root || path.hasPrefix(root + "/")
        }
        func isUnavailable(_ target: Destination) -> Bool {
            guard case .folder(let folder) = target else { return false }
            return belongsToVolume(folder)
        }
        backHistory.removeAll(where: isUnavailable)
        forwardHistory.removeAll(where: isUnavailable)

        if belongsToVolume(directory) {
            let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
            let fallback = Self.canonicalFolderURL(belongsToVolume(home) ? URL(fileURLWithPath: "/", isDirectory: true) : home)
            if !isBrowsingFolder {
                lastFolder = fallback
                onDirectoryChange?()
                contentRefresh.reload(quietly: true)
            } else {
                load(.folder(fallback))
            }
        }
        compactHistory()
    }

    func showRecentItems() {
        showSearch(.recentItems)
    }

    func showTag(_ name: String) {
        showSearch(.tag(name))
    }

    private func showSearch(_ target: Destination) {
        if destination == target { reload() }
        else { navigate(to: target) }
    }

    private func navigate(to target: Destination, preservingExtractedSelection: Bool = false) {
        guard target != destination else { return }
        backHistory.append(destination)
        forwardHistory.removeAll()
        load(target, preservingExtractedSelection: preservingExtractedSelection)
    }

    func goBack() {
        stepHistory(from: &backHistory, into: &forwardHistory)
    }

    func goForward() {
        stepHistory(from: &forwardHistory, into: &backHistory)
    }

    private func stepHistory(from source: inout [Destination], into opposite: inout [Destination]) {
        while let candidate = source.popLast() {
            guard candidate != destination, isReachable(candidate) else { continue }
            if isReachable(destination), opposite.last != destination {
                opposite.append(destination)
            }
            load(candidate)
            return
        }
    }

    private func isReachable(_ target: Destination) -> Bool {
        guard case .folder(let folder) = target else { return true }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func compactHistory() {
        backHistory = Self.deduplicatedHistory(backHistory, excludingCurrent: destination)
        forwardHistory = Self.deduplicatedHistory(forwardHistory, excludingCurrent: destination)
    }

    private static func deduplicatedHistory(_ items: [Destination], excludingCurrent current: Destination) -> [Destination] {
        var result: [Destination] = []
        result.reserveCapacity(items.count)
        for item in items where result.last != item {
            result.append(item)
        }
        while result.last == current {
            result.removeLast()
        }
        return result
    }

    func goUp() {
        if canGoUp { navigate(to: directory.deletingLastPathComponent()) }
    }

    func open(_ entry: FileEntry) {
        openEntries([entry])
    }

    func openItems(_ items: Set<URL>) {
        let chosen = entries(matching: items)
        openEntries(chosen)
    }

    private func openEntries(_ chosen: [FileEntry]) {
        guard !chosen.isEmpty else { return }
        recordOpen()
        if chosen.count == 1, let item = chosen.first, item.isFolder {
            navigate(to: item.url)
            return
        }
        OpenSelection.open(chosen, in: self)
    }

    func canOpenInNewTabs(_ items: Set<URL>) -> Bool {
        let chosen = entries(matching: items)
        return onOpenInNewTab != nil && !chosen.isEmpty && chosen.allSatisfy(\.isFolder)
    }

    func openInNewTabs(_ items: Set<URL>) {
        guard canOpenInNewTabs(items), let open = onOpenInNewTab else { return }
        entries(matching: items).forEach { open($0.url) }
    }

    func addToShelf(_ items: Set<URL>) {
        let chosen = urls(for: items)
        if !showsTrash, !chosen.isEmpty { onAddToShelf?(chosen) }
    }

    func showPreview(_ items: Set<URL>) {
        let entries = entries(matching: items)
        if !entries.isEmpty { onPreview?(entries) }
    }

    func showInfo(_ items: Set<URL> = []) {
        let chosen = urls(for: items)
        if !chosen.isEmpty {
            inspectedItems = InfoRequest(urls: chosen)
        } else if items.isEmpty && isBrowsingFolder {
            inspectedItems = InfoRequest(urls: [directory])
        }
    }

    func dismissInfo() {
        inspectedItems = nil
    }

    func setContentActive(_ active: Bool, revalidation: BrowserContentRefresh.Revalidation) {
        if active {
            let currentHidden = defaults.bool(forKey: "showsHiddenItems")
            if settings.showsHiddenItems != currentHidden { settings.showsHiddenItems = currentHidden }
            showsHidden = settings.showsHiddenItems
            openError = nil
        }
        contentRefresh.setActive(active, includeHidden: showsHidden, revalidation: revalidation)
        if active, !isContentActive { refreshSubfolderSearch() }
        isContentActive = active
        if active { _ = visitPendingDestinationFolder() }
    }

    func beginEditing(_ request: BrowserEdit) {
        guard !isUpdatingFiles, request != .createFolder || isBrowsingFolder else { return }
        var selection: NSRange?
        switch request {
        case .createFolder:
            editText = L10n.text("未命名資料夾")
        case .rename(let item):
            guard let entry = entries(matching: [item]).first else { return }
            editText = item.lastPathComponent
            if !entry.isFolder, !item.pathExtension.isEmpty {
                let stem = (editText as NSString).deletingPathExtension
                selection = NSRange(location: 0, length: stem.utf16.count)
            }
        case .renameItems(let items):
            // Start from the first item's name so a small edit is enough.
            guard items.count > 1, let first = items.first else { return }
            editText = first.deletingPathExtension().lastPathComponent
        case .goToFolder:
            if editing != .goToFolder { editText = directory.path }
        case .createTag:
            editText = ""
            editTagColor = .red
        case .renameTag(let name):
            editText = name
            editTagColor = sidebar.tag(named: name).color
        }
        initialEditSelection = selection
        editGeneration &+= 1
        editing = request
    }

    func cancelEditing() { editing = nil }

    func commitEditing() {
        guard let editing, !isUpdatingFiles else { return }
        do {
            switch editing {
            case .createFolder:
                let name = try LocalFileOperations.checkedName(editText)
                let folder = directory
                updateFiles { try LocalFileOperations.createFolder(named: name, in: folder) }
            case .rename(let item):
                let name = try LocalFileOperations.checkedName(editText)
                updateFiles { try LocalFileOperations.rename(item, to: name) }
            case .renameItems(let items):
                let name = try LocalFileOperations.checkedName(editText)
                updateFiles { try LocalFileOperations.renameNumbered(items, to: name) }
            case .goToFolder:
                let path = (editText.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
                if !path.isEmpty {
                    navigate(to: URL(fileURLWithPath: path, isDirectory: true, relativeTo: directory).absoluteURL)
                }
            case .createTag(let items):
                try createTag(named: editText, color: editTagColor, on: urls(for: items))
                if !sidebar.showsTags { sidebar.showsTags = true }
            case .renameTag(let oldName):
                let tag = FileTag(name: try FinderTags.checkedTagName(editText), color: editTagColor)
                sidebar.tagEdits.apply(to: oldName, replacingWith: tag, from: self)
            }
            self.editing = nil
        } catch {
            openError = error.localizedDescription
        }
    }

    func recordOpen() {
        openGeneration &+= 1
    }

    func urls(for items: Set<URL>) -> [URL] {
        entries(matching: items).map(\.url)
    }

    private func refreshTagColors() {
        entries = resolveTagColors(entries)
        for (folder, children) in expandedFolders {
            expandedFolders[folder] = resolveTagColors(children)
        }
    }

    struct NavigationState: Equatable {
        let destination: Destination
        let back: [Destination]
        let forward: [Destination]
    }

    var navigationState: NavigationState {
        NavigationState(destination: destination, back: backHistory, forward: forwardHistory)
    }

    func restoreNavigation(_ state: NavigationState) {
        backHistory = state.back
        forwardHistory = state.forward
        if destination != state.destination { load(state.destination, readWhenInactive: false) }
        refreshTagColors()
    }

    func sidebarTagDidChange(_ name: String, replacement: FileTag?) {
        if let replacement {
            if replacement.name != name { renameTagInHistory(from: name, to: replacement.name) }
            refreshTagColors()
        } else {
            removeTagFromHistory(name)
        }
    }

    private func removeTagFromHistory(_ tagName: String) {
        backHistory.removeAll { $0 == .tag(tagName) }
        forwardHistory.removeAll { $0 == .tag(tagName) }
        if destination == .tag(tagName) {
            load(.folder(lastFolder), readWhenInactive: false)
        }
        compactHistory()
    }

    private func renameTagInHistory(from oldName: String, to newName: String) {
        let updated = Destination.tag(newName)
        backHistory = backHistory.map { $0 == .tag(oldName) ? updated : $0 }
        forwardHistory = forwardHistory.map { $0 == .tag(oldName) ? updated : $0 }
        if destination == .tag(oldName) {
            load(updated, readWhenInactive: false)
        }
        compactHistory()
    }

    func revealAfterInstall(from source: Destination, into applications: URL) {
        let folder = Self.canonicalFolderURL(applications)
        // Only the initiating tab should navigate, even if installation finished while it was hidden.
        if destination == source && source != .folder(folder) { installedApplicationsFolder = folder }
    }

    /// The item directly inside `folder` that leads to `descendant`.
    nonisolated static func child(of folder: URL, containing descendant: URL) -> URL? {
        let parent = canonicalFolderPath(folder)
        let path = canonicalFolderPath(descendant)
        let prefix = parent == "/" ? "/" : parent + "/"
        guard path.hasPrefix(prefix), let name = path.dropFirst(prefix.count).split(separator: "/").first else { return nil }
        return folder.appendingPathComponent(String(name), isDirectory: true)
    }

    nonisolated static func canonicalSelectionPath(_ url: URL) -> String {
        url.deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .appendingPathComponent(url.lastPathComponent, isDirectory: false)
            .path
    }

    func revealAfterExtraction(from source: Destination, items: [URL]) {
        guard !items.isEmpty, destination == source else { return }
        setPendingSelection(items)
        if !isBrowsingFolder, let first = items.first {
            let folder = Self.canonicalFolderURL(first.deletingLastPathComponent())
            if source != .folder(folder) {
                extractedItemsFolder = folder
            }
        }
    }

    /// Browses to `folder` if needed and selects `items` once its contents are read.
    func reveal(_ items: [URL], in folder: URL) {
        search.hide()
        let target = Destination.folder(Self.canonicalFolderURL(folder))
        if destination == target {
            selectItems([])
            setPendingSelection(items)
            reload()
        } else {
            setPendingSelection(items)
            navigate(to: target, preservingExtractedSelection: true)
        }
    }

    private func setPendingSelection(_ items: [URL]) {
        pendingExtractedSelectionPaths = Set(items.map(Self.canonicalSelectionPath))
        activeExtractedSelection = []
    }

    private func visitPendingDestinationFolder() -> Bool {
        if let folder = installedApplicationsFolder {
            installedApplicationsFolder = nil
            navigate(to: folder)
            return true
        }
        if let folder = extractedItemsFolder {
            extractedItemsFolder = nil
            navigate(to: .folder(folder), preservingExtractedSelection: true)
            return true
        }
        return false
    }

    func receive(_ result: FileOperationHistory.Completion) {
        if case .finderCleanup(let warning) = result {
            contentRefresh.reload(quietly: true)
            refreshSubfolderSearch()
            if let warning { showOperationMessage(warning) }
            return
        }
        if !visitPendingDestinationFolder() { reload() }
        showOperationMessage(result.message)
    }

    func showOperationMessage(_ message: String?) { openError = message }

    func reload() {
        contentRefresh.reload()
        refreshSubfolderSearch()
    }

    private func applyContentChange(_ change: BrowserContentRefresh.Change) {
        switch change {
        case .loading:
            isLoading = true
            readError = nil
            openError = nil
        case .paused:
            isLoading = false
        case .root(let result):
            switch result {
            case .success(let files):
                contentsReadGeneration &+= 1
                let resolved = resolveTagColors(files)
                if entries != resolved { entries = resolved }
                readError = nil
                if showsTrash, let request = trashRecovery,
                   (try? request.remainingItems().isEmpty) == true { fileHistory.clearTrashFailure() }
            case .failure(let error):
                entries = []
                readError = error.localizedDescription
                pendingExtractedSelectionPaths.removeAll()
                activeExtractedSelection.removeAll()
            }
            pruneExpandedFolders()
            isLoading = false
            applyPendingExtractedSelection(fromRoot: true)
        case .folder(let folder, let result):
            switch result {
            case .success(let children):
                contentsReadGeneration &+= 1
                let resolved = resolveTagColors(children)
                if expandedFolders[folder] != resolved { expandedFolders[folder] = resolved }
            case .failure(let error):
                expandedFolders[folder] = nil
                inlineExpansions.remove(folder)
                if let index = columnPath.firstIndex(of: folder) {
                    columnPath.removeSubrange(index...)
                }
                openError = L10n.text("無法展開「%@」：%@", name(for: folder), error.localizedDescription)
            }
            pruneExpandedFolders()
            applyPendingExtractedSelection(fromRoot: false)
        }
    }

    private func applyPendingExtractedSelection(fromRoot: Bool) {
        guard !isFiltering, !pendingExtractedSelectionPaths.isEmpty else { return }
        // Resolve parent symlinks only for possible matches, not every file in a large folder.
        let names = Set(pendingExtractedSelectionPaths.map { ($0 as NSString).lastPathComponent })
        var matched: Set<URL> = []
        func collect(_ files: [FileEntry]) {
            for entry in files where names.contains(entry.url.lastPathComponent) {
                if pendingExtractedSelectionPaths.remove(Self.canonicalSelectionPath(entry.url)) != nil {
                    matched.insert(entry.id)
                    if pendingExtractedSelectionPaths.isEmpty { break }
                }
            }
        }
        collect(entries)
        for children in expandedFolders.values where !pendingExtractedSelectionPaths.isEmpty { collect(children) }
        if !matched.isEmpty {
            selectionRevealGeneration &+= 1
            activeExtractedSelection.formUnion(matched)
            if displayMode == .columns,
               let column = FileListing.Column(folder: activeColumn, browser: self),
               !column.matchingIDs(activeExtractedSelection).isEmpty {
                selectColumnItems(activeExtractedSelection, in: activeColumn)
            } else {
                selectItems(activeExtractedSelection)
            }
        }
        let awaitsExpandedChildren = fromRoot ? !expandedFolders.isEmpty : !contentRefresh.loadingFolders.isEmpty
        if pendingExtractedSelectionPaths.isEmpty || (!isLoading && !awaitsExpandedChildren) {
            pendingExtractedSelectionPaths.removeAll()
            activeExtractedSelection.removeAll()
        }
    }

    private func pruneExpandedFolders() {
        guard !isAwaitingMatches else { return }
        if !inlineExpansions.isEmpty {
            let listEntries = outline.rows(from: entries + subfolderMatches)
            let surviving = inlineExpansions.intersection(listEntries.lazy.filter(\.canExpand).map(\.url))
            if surviving != inlineExpansions { inlineExpansions = surviving }
        }

        let hadColumnPath = !columnPath.isEmpty || activeColumn != nil
        let columnRoots = hadColumnPath ? displayedEntries : []
        var columnEntries = columnRoots
        var validDepth = 0
        for folder in columnPath {
            guard columnEntries.contains(where: { $0.url == folder && $0.canExpand }) else { break }
            validDepth += 1
            columnEntries = expandedFolders[folder] ?? []
        }
        if validDepth < columnPath.count { columnPath.removeSubrange(validDepth...) }
        if let activeColumn, !columnPath.contains(activeColumn) { self.activeColumn = nil }

        let retained = inlineExpansions.union(columnPath)
        for folder in Array(expandedFolders.keys) where !retained.contains(folder) {
            expandedFolders[folder] = nil
        }
        contentRefresh.retainExpandedFolders(Set(expandedFolders.keys))
        if !selection.isEmpty { selectItems(selection) }
    }

    private func resolveTagColors(_ files: [FileEntry]) -> [FileEntry] {
        let overrides = sidebar.tagColorsByName
        guard !overrides.isEmpty else { return files }
        return files.map { entry in
            guard !entry.tags.isEmpty else { return entry }
            let updatedTags = entry.tags.map { tag -> FileTag in
                guard let configured = overrides[tag.name], configured != tag.color else { return tag }
                return FileTag(name: tag.name, color: configured)
            }
            guard updatedTags != entry.tags else { return entry }
            var copy = entry
            copy.tags = updatedTags
            return copy
        }
    }

    func enableFileIcons() {
        if !fileIconsEnabled { fileIconsEnabled = true }
    }

    private func load(_ target: Destination, readWhenInactive: Bool = true, preservingExtractedSelection: Bool = false) {
        installedApplicationsFolder = nil
        extractedItemsFolder = nil
        if !preservingExtractedSelection {
            pendingExtractedSelectionPaths.removeAll()
            activeExtractedSelection.removeAll()
            // Like Finder, returning to an enclosing folder selects the folder just left.
            if case .folder(let from) = destination, case .folder(let to) = target,
               let child = Self.child(of: to, containing: from) {
                pendingExtractedSelectionPaths = [Self.canonicalSelectionPath(child)]
            }
        }
        let wasGrouped = groupsFilesByAddedDate
        if showsRecentItems != (target == .recentItems) { tableSort = nil }
        if case .folder(let folder) = target { lastFolder = folder }
        destination = target
        displayMode = settings.displayMode(for: target)
        if groupsFilesByAddedDate != wasGrouped { tableSort = nil }
        entries = []
        columnPath = []
        activeColumn = nil
        pruneExpandedFolders()
        editing = nil
        inspectedItems = nil
        search.hide()
        contentRefresh.navigate(to: target, readWhenInactive: readWhenInactive)
        onDirectoryChange?()
    }

    nonisolated static func readContents(of folder: URL, includeHidden: Bool) async throws -> [FileEntry] {
        try await readContents(at: .folder(folder), includeHidden: includeHidden)
    }

    nonisolated static func readContents(at destination: Destination, includeHidden: Bool) async throws -> [FileEntry] {
        switch destination {
        case .folder(let folder):
            let reader = Task.detached(priority: .userInitiated) {
                try read(folder, includeHidden: includeHidden)
            }
            return try await withTaskCancellationHandler {
                try await reader.value
            } onCancel: {
                reader.cancel()
            }
        case .recentItems:
            return try await SpotlightFileSearch.read(in: .recents, includeHidden: includeHidden)
        case .tag(let name):
            return try await SpotlightFileSearch.read(in: .tag(name), includeHidden: includeHidden)
        }
    }

    // Tag names are read separately. Fetching them with the rest costs a lookup for every file.
    private nonisolated static let entryKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isPackageKey, .isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey, .hasHiddenExtensionKey,
        .fileSizeKey, .contentModificationDateKey, .addedToDirectoryDateKey
    ]

    private nonisolated static func read(_ folder: URL, includeHidden: Bool) throws -> [FileEntry] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(entryKeys), options: includeHidden ? [] : [.skipsHiddenFiles]
        )
        return try readEntries(at: urls).sorted { first, second in
            if first.isFolder != second.isFolder { return first.isFolder }
            return first.name.localizedStandardCompare(second.name) == .orderedAscending
        }
    }

    /// Reads the entries on every core, since each file costs a few system calls.
    private nonisolated static func readEntries(at urls: [URL]) throws -> [FileEntry] {
        let batch = 256
        // Cancellation is only visible on this thread, so it is checked between groups of batches.
        let group = batch * 16
        var files: [FileEntry] = []
        files.reserveCapacity(urls.count)
        var fileKinds: [String: FileEntry.FileKind] = [:]
        for groupStart in stride(from: 0, to: urls.count, by: group) {
            try Task.checkCancellation()
            let groupEnd = min(urls.count, groupStart + group)
            let batches = (groupEnd - groupStart + batch - 1) / batch
            let knownKinds = fileKinds
            var parts = [(entries: [FileEntry], kinds: [String: FileEntry.FileKind])](
                repeating: ([], [:]), count: batches
            )
            parts.withUnsafeMutableBufferPointer { parts in
                // Each batch writes only its own element.
                nonisolated(unsafe) let parts = parts
                DispatchQueue.concurrentPerform(iterations: batches) { index in
                    let start = groupStart + index * batch
                    var kinds = knownKinds
                    let entries = urls[start..<min(groupEnd, start + batch)].map { readEntry(at: $0, fileKinds: &kinds) }
                    parts[index] = (entries, kinds)
                }
            }
            for part in parts {
                files.append(contentsOf: part.entries)
                fileKinds.merge(part.kinds) { known, _ in known }
            }
        }
        return files
    }

    nonisolated static func readEntry(at url: URL) -> FileEntry {
        var fileKinds: [String: FileEntry.FileKind] = [:]
        return readEntry(at: url, fileKinds: &fileKinds)
    }

    private nonisolated static func readEntry(at url: URL, fileKinds: inout [String: FileEntry.FileKind]) -> FileEntry {
        let values = try? url.resourceValues(forKeys: entryKeys)
        let target: URLResourceValues?
        if values?.isSymbolicLink == true {
            target = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        } else {
            target = values
        }
        let isFolder = target?.isDirectory == true && target?.isPackage != true
        let fileExtension = url.pathExtension.lowercased()
        let kind: FileEntry.FileKind
        if isFolder {
            kind = .folder
        } else if let cached = fileKinds[fileExtension] {
            kind = cached
        } else {
            let description = fileExtension.isEmpty ? nil : UTType(filenameExtension: fileExtension)?.localizedDescription
            kind = description.map(FileEntry.FileKind.systemDescription) ?? .file
            fileKinds[fileExtension] = kind
        }
        let filename = url.lastPathComponent
        // Ordinary files with visible extensions already have their display name.
        let name: String
        if values?.isRegularFile == true, values?.isPackage == false, values?.isSymbolicLink == false,
           values?.isAliasFile == false, values?.hasHiddenExtension == false,
           filename.rangeOfCharacter(from: .controlCharacters) == nil {
            name = filename
        } else {
            name = (try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? filename
        }
        let tagNames = FinderTags.tagNames(of: url, isSymbolicLink: values?.isSymbolicLink == true)
        let fileTags = tagNames.isEmpty ? [] : FinderTags.readFileTags(at: url, knownNames: tagNames)
        return FileEntry(
            url: url,
            name: name,
            isFolder: isFolder,
            isSymbolicLink: values?.isSymbolicLink == true,
            fileKind: kind,
            fileSize: isFolder ? -1 : Int64(values?.fileSize ?? -1),
            modified: values?.contentModificationDate ?? .distantPast,
            added: values?.addedToDirectoryDate ?? .distantPast,
            tags: fileTags
        )
    }
}
