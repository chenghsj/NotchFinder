import Foundation
import Observation

@MainActor
@Observable
final class BrowserContentRefresh {
    enum Revalidation {
        case immediately, quietly, afterDelay
    }

    enum Change {
        case loading, paused
        case root(Result<[FileEntry], Error>)
        case folder(URL, Result<[FileEntry], Error>)
    }

    @MainActor
    struct Source {
        typealias Watch = @MainActor (Set<URL>, @escaping @MainActor () -> Void,
                                      @escaping @MainActor ([String], Bool) -> Void) -> FolderChangeMonitor?
        var read: @MainActor (FileBrowser.Destination, Bool) async throws -> [FileEntry]
        var searchUpdates: @MainActor (SpotlightFileSearch.Scope, Bool) -> AsyncThrowingStream<[FileEntry], Error>
        var watch: Watch = FolderChangeMonitor.init(directories:onFailure:receive:)
        var searchNames: @Sendable (SpotlightFileSearch.Scope, Bool) async throws -> [FileEntry] = {
            try await SpotlightFileSearch.read(in: $0, includeHidden: $1)
        }

        static let live = Self(read: FileBrowser.readContents(at:includeHidden:),
                               searchUpdates: SpotlightFileSearch.updates(in:includeHidden:))
    }

    private(set) var loadingFolders: Set<URL> = []
    @ObservationIgnored private let source: Source
    @ObservationIgnored private let deliver: (Change) -> Void
    @ObservationIgnored private var destination: FileBrowser.Destination
    @ObservationIgnored private var includeHidden: Bool
    @ObservationIgnored private var active = false
    @ObservationIgnored private var hasLoaded = false
    @ObservationIgnored private let fileHistory: FileOperationHistory
    @ObservationIgnored private var waitingForIdle = false
    @ObservationIgnored private var expandedFolders: Set<URL> = []
    @ObservationIgnored private var folderMonitor: FolderChangeMonitor?
    @ObservationIgnored private var entryMonitors: [URL: DirectoryEntryMonitor] = [:]
    @ObservationIgnored private var watchedFolders: Set<URL> = []
    @ObservationIgnored private var watchID: UUID?
    @ObservationIgnored private var pendingFolders: Set<URL> = []
    @ObservationIgnored private var rootTask: Task<Void, Never>?
    @ObservationIgnored private var folderTasks: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored private var catchUpTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    init(destination: FileBrowser.Destination, includeHidden: Bool, source: Source,
         fileHistory: FileOperationHistory, deliver: @escaping (Change) -> Void) {
        self.destination = destination
        self.includeHidden = includeHidden
        self.source = source
        self.fileHistory = fileHistory
        self.deliver = deliver
    }

    deinit {
        rootTask?.cancel()
        catchUpTask?.cancel()
        refreshTask?.cancel()
        folderTasks.values.forEach { $0.cancel() }
    }

    func setActive(_ active: Bool, includeHidden: Bool, revalidation: Revalidation) {
        guard active != self.active else { return }
        self.active = active
        guard active else {
            stopWatching()
            cancelReads()
            deliver(.paused)
            return
        }

        let hiddenItemsChanged = self.includeHidden != includeHidden
        self.includeHidden = includeHidden
        updateWatch()
        if revalidation == .immediately || hiddenItemsChanged || destination.spotlightSearch != nil || (!hasLoaded && rootTask == nil) {
            reload()
        } else if revalidation == .quietly {
            reload(quietly: hasLoaded)
        } else {
            // A quickly cycled tab can display its cached listing without starting a new read.
            catchUpTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                await self?.rootTask?.value
                guard let self, !Task.isCancelled else { return }
                catchUpTask = nil
                reload(quietly: hasLoaded)
            }
        }
    }

    func navigate(to destination: FileBrowser.Destination, readWhenInactive: Bool) {
        stopWatching()
        cancelReads()
        self.destination = destination
        hasLoaded = false
        updateWatch()
        if active || readWhenInactive { reload() }
        else { deliver(.paused) }
    }

    func setIncludesHidden(_ value: Bool) {
        guard includeHidden != value else { return }
        includeHidden = value
        hasLoaded = false
        if active { reload() }
    }

    func reload(quietly: Bool = false) {
        cancelReads()
        // This read already covers every change received before it started.
        cancelPendingRefresh()
        readRoot(quietly: quietly, refreshingExpandedFolders: nil)
    }

    // A full reload refreshes every surviving expansion. An event supplies just its affected folders.
    private func readRoot(quietly: Bool, refreshingExpandedFolders folders: Set<URL>?) {
        let target = destination
        let includeHidden = includeHidden
        let liveSearch = active ? target.spotlightSearch : nil
        if !quietly { deliver(.loading) }

        rootTask = Task { [weak self, source] in
            defer {
                if let self, !Task.isCancelled {
                    rootTask = nil
                    scheduleRefresh()
                }
            }
            do {
                try Task.checkCancellation()
                if let liveSearch {
                    var firstSnapshot = true
                    for try await files in source.searchUpdates(liveSearch, includeHidden) {
                        try Task.checkCancellation()
                        guard let self else { return }
                        // FSEvents owns subsequent changes inside watched directories. A new
                        // subscription still catches up after a manual reload or a paused tab.
                        let refresh = firstSnapshot ? folders : expandedFolders.subtracting(watchedFolders)
                        applyRoot(files, refreshingExpandedFolders: refresh)
                        firstSnapshot = false
                    }
                } else {
                    let files = try await source.read(target, includeHidden)
                    try Task.checkCancellation()
                    self?.applyRoot(files, refreshingExpandedFolders: folders)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.hasLoaded = false
                self?.deliver(.root(.failure(error)))
            }
        }
    }

    func expand(_ folder: URL) {
        expandedFolders.insert(folder)
        updateWatch()
        readExpandedFolder(folder)
    }

    func retainExpandedFolders(_ folders: Set<URL>) {
        for folder in expandedFolders.subtracting(folders) {
            folderTasks.removeValue(forKey: folder)?.cancel()
            loadingFolders.remove(folder)
            pendingFolders.remove(folder)
        }
        expandedFolders = folders
        updateWatch()
    }

    private func cancelReads() {
        catchUpTask?.cancel()
        catchUpTask = nil
        rootTask?.cancel()
        rootTask = nil
        for task in folderTasks.values { task.cancel() }
        folderTasks.removeAll()
        if !loadingFolders.isEmpty { loadingFolders.removeAll() }
    }

    private func applyRoot(_ files: [FileEntry], refreshingExpandedFolders folders: Set<URL>?) {
        hasLoaded = true
        deliver(.root(.success(files)))
        // Delivering the root prunes folders that have been removed or collapsed.
        let retained = folders.map { expandedFolders.intersection($0) } ?? expandedFolders
        for folder in retained { readExpandedFolder(folder) }
    }

    private func readExpandedFolder(_ folder: URL) {
        folderTasks[folder]?.cancel()
        loadingFolders.insert(folder)
        let includeHidden = includeHidden
        folderTasks[folder] = Task { [weak self, source] in
            let result: Result<[FileEntry], Error>
            do {
                try Task.checkCancellation()
                result = .success(try await source.read(.folder(folder), includeHidden))
            } catch {
                result = .failure(error)
            }
            guard let self, !Task.isCancelled, expandedFolders.contains(folder) else { return }
            folderTasks[folder] = nil
            loadingFolders.remove(folder)
            deliver(.folder(folder, result))
        }
    }

    private func updateWatch() {
        guard active else { return }
        let roots: Set<URL> = switch destination {
        case .folder(let root): [root]
        case .tag: expandedFolders
        case .recentItems: []
        }
        updateEntryMonitors(for: roots.union(expandedFolders))
        guard roots != watchedFolders else { return }
        let retained = watchedFolders.intersection(roots)
        if roots.isEmpty {
            stopWatching()
            return
        }
        let id = UUID()
        folderMonitor = source.watch(roots, { [weak self] in
            guard let self, watchID == id else { return }
            // Keep the vnode watches and allow the next refresh to retry FSEvents.
            watchID = nil
            folderMonitor = nil
            watchedFolders = []
        }) { [weak self] paths, rescan in
            guard let self, watchID == id else { return }
            receiveFolderChanges(paths, rescan: rescan)
        }
        watchedFolders = roots
        watchID = id
        // Events still queued on the retired stream may not reach its callback.
        pendingFolders.formUnion(retained)
        scheduleRefresh()
    }

    private func updateEntryMonitors(for folders: Set<URL>) {
        // Bound open descriptors even for very wide outlines. Keep existing
        // watches alive while a sibling is expanded or collapsed.
        for folder in Array(entryMonitors.keys) where !folders.contains(folder) {
            entryMonitors[folder] = nil
        }
        func watch(_ folder: URL) {
            guard entryMonitors[folder] == nil else { return }
            entryMonitors[folder] = DirectoryEntryMonitor(folder: folder) { [weak self] invalidated in
                guard let self, active else { return }
                if invalidated { entryMonitors[folder] = nil }
                pendingFolders.insert(folder)
                scheduleRefresh()
            }
        }
        if case .folder(let root) = destination { watch(root) }
        for folder in folders {
            guard entryMonitors.count < 32 else { break }
            watch(folder)
        }
    }

    private func stopWatching() {
        watchID = nil
        folderMonitor = nil
        entryMonitors.removeAll()
        watchedFolders = []
        cancelPendingRefresh()
    }

    private func cancelPendingRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        pendingFolders.removeAll()
    }

    func receiveFolderChanges(_ paths: [String], rescan: Bool) {
        if rescan {
            pendingFolders.formUnion(watchedFolders.union(expandedFolders))
        } else {
            let changed = Set(paths)
            let parents = Set(changed.map { ($0 as NSString).deletingLastPathComponent })
            func isAffected(_ path: String) -> Bool {
                if parents.contains(path) { return true }
                // Replacing a directory can change its entire expanded subtree in a single event.
                var ancestor = path
                while !ancestor.isEmpty {
                    if changed.contains(ancestor) { return true }
                    if ancestor == "/" { break }
                    ancestor = (ancestor as NSString).deletingLastPathComponent
                }
                return false
            }
            for folder in watchedFolders.union(expandedFolders) {
                let path = folder.resolvingSymlinksInPath().path
                // FSEvents can report the /private path of macOS system folders.
                let privatePath = "/private" + path
                if isAffected(path) ||
                    (isAffected(privatePath) &&
                     URL(fileURLWithPath: privatePath, isDirectory: true).resolvingSymlinksInPath().path == path) {
                    pendingFolders.insert(folder)
                }
            }
        }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard active, !pendingFolders.isEmpty, refreshTask == nil, !waitingForIdle, canReadFolders else { return }
        if fileHistory.isRunning {
            // A skipped Finder cleanup has no completion message. Observe the queue
            // itself once, regardless of how many events arrive while it is busy.
            waitingForIdle = true
            withObservationTracking {
                _ = fileHistory.isRunning
            } onChange: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.waitingForIdle = false
                    self.scheduleRefresh()
                }
            }
            return
        }
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            refreshTask = nil
            guard canReadFolders, !fileHistory.isRunning else {
                scheduleRefresh()
                return
            }
            let folders = pendingFolders
            pendingFolders.removeAll()
            if case .folder(let root) = destination, folders.contains(root) {
                readRoot(quietly: true, refreshingExpandedFolders: folders)
            } else {
                for folder in folders.intersection(expandedFolders) { readExpandedFolder(folder) }
            }
        }
    }

    // A live Spotlight subscription stays open while its expanded directories change.
    private var canReadFolders: Bool { rootTask == nil || destination.spotlightSearch != nil }
}
