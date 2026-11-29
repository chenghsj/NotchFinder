import AppKit
import UniformTypeIdentifiers

extension FileBrowser {
    // MARK: - Open With

    func compatibleApplications(for items: Set<URL>) -> [CompatibleApplication] {
        guard !showsTrash else { return [] }
        let chosen = urls(for: items)
        guard let first = chosen.first else { return [] }
        var candidates = NSWorkspace.shared.urlsForApplications(toOpen: first).map(\.standardizedFileURL)
        if chosen.count > 1 {
            for item in chosen.dropFirst() {
                let allowed = Set(NSWorkspace.shared.urlsForApplications(toOpen: item).map(\.standardizedFileURL))
                candidates.removeAll { !allowed.contains($0) }
            }
        }
        let firstDefault = NSWorkspace.shared.urlForApplication(toOpen: first)?.standardizedFileURL
        let commonDefault = chosen.dropFirst().reduce(firstDefault) { partial, item in
            guard let partial else { return nil }
            return NSWorkspace.shared.urlForApplication(toOpen: item)?.standardizedFileURL == partial ? partial : nil
        }
        var seen: Set<URL> = []
        let unique = candidates.filter { seen.insert($0).inserted }
        let mapped = unique.map { appURL -> CompatibleApplication in
            let rawName = (try? appURL.resourceValues(forKeys: [.localizedNameKey]).localizedName)
                ?? appURL.deletingPathExtension().lastPathComponent
            let cleanName = rawName.lowercased().hasSuffix(".app") ? String(rawName.dropLast(4)) : rawName
            return CompatibleApplication(url: appURL, name: cleanName, isDefault: appURL == commonDefault)
        }
        return mapped.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    func openItems(_ items: Set<URL>, with applicationURL: URL) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        recordOpen()
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(chosen, withApplicationAt: applicationURL, configuration: configuration) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor in
                self?.showOperationMessage(error.localizedDescription)
            }
        }
    }

    func chooseApplicationToOpen(_ items: Set<URL>) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = DiskImageInstall.applicationsDirectory
        panel.prompt = L10n.text("開啟")
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let appURL = panel.url else { return }
            self?.openItems(items, with: appURL)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    // MARK: - Finder Tags

    func availableTags(for items: Set<URL>) -> (tags: [FileTag], common: Set<String>, partial: Set<String>, hasAny: Bool) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return (sidebar.allTags, [], [], false) }
        let fallbackColors = sidebar.tagColorsByName
        let state = LocalFileOperations.tags(for: chosen, fallbackColors: fallbackColors)
        var seen: Set<String> = []
        var merged: [FileTag] = []
        for tag in sidebar.allTags + state.ordered where seen.insert(tag.name).inserted {
            let color = fallbackColors[tag.name] ?? tag.color
            merged.append(FileTag(name: tag.name, color: color))
        }
        let partial = state.any.subtracting(state.common)
        return (merged, state.common, partial, !state.any.isEmpty)
    }

    func toggleTag(_ tag: FileTag, on items: Set<URL>) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        let fallbackColors = sidebar.tagColorsByName
        updateFiles { try LocalFileOperations.toggleTag(tag, on: chosen, fallbackColors: fallbackColors) }
    }

    func removeTag(named name: String, from items: Set<URL>) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        let fallbackColors = sidebar.tagColorsByName
        updateFiles { try LocalFileOperations.removeTag(named: name, from: chosen, fallbackColors: fallbackColors) }
    }

    func clearTags(on items: Set<URL>) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        updateFiles { try LocalFileOperations.clearTags(on: chosen) }
    }

    func setSidebarTagColor(_ color: FinderTagColor, for tagName: String) {
        sidebar.setTagColor(color, for: tagName)
        let localCandidates = entries.map(\.url) + expandedFolders.values.flatMap { $0.map(\.url) }
        refreshTagColors()
        let updated = FileTag(name: tagName, color: color)
        updateTaggedFiles(named: tagName, localCandidates: localCandidates) { targets, fallbackColors in
            try LocalFileOperations.replaceTag(named: tagName, with: updated, on: targets, fallbackColors: fallbackColors)
        }
    }

    func deleteSidebarTag(_ tagName: String) {
        let localCandidates = entries.map(\.url) + expandedFolders.values.flatMap { $0.map(\.url) }
        sidebar.deleteTag(tagName)
        removeTagFromHistory(tagName)
        updateTaggedFiles(named: tagName, localCandidates: localCandidates) { targets, fallbackColors in
            try LocalFileOperations.removeTag(named: tagName, from: targets, fallbackColors: fallbackColors)
        }
    }

    func updateTaggedFiles(
        named tagName: String,
        localCandidates: [URL],
        operation: @escaping @Sendable ([URL], [String: FinderTagColor]) throws -> [FileReversal]
    ) {
        guard !isUpdatingFiles else { return }
        let fallbackColors = sidebar.tagColorsByName
        let source = contentSource
        runFileOperation { [fileHistory] in
            let spotlightURLs = (try? await source.read(.tag(tagName), true).map(\.url)) ?? []
            var seen: Set<String> = []
            let targets = (localCandidates + spotlightURLs).filter { seen.insert($0.standardizedFileURL.path).inserted }
            return .files(await fileHistory.perform {
                try operation(targets, fallbackColors)
            })
        }
    }

    // MARK: - File Operations & Trash

    func revealInFinder(_ items: Set<URL>) {
        let chosen = urls(for: items)
        if !chosen.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(chosen) }
    }

    func copyItems(_ items: Set<URL>) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        _ = pasteboard.writeObjects(chosen.map { $0 as NSURL })
    }

    func copyPaths(_ items: Set<URL>) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        _ = pasteboard.setString(chosen.map(\.path).joined(separator: "\n"), forType: .string)
    }

    func pasteItems(cleanupInstaller: Bool = false) {
        guard isBrowsingFolder else { return }
        pasteItems(ClipboardContents.fileURLs(from: .general), cleanupInstaller: cleanupInstaller)
    }

    func pasteItems(_ sources: [URL], cleanupInstaller: Bool) {
        guard isBrowsingFolder else { return }
        guard !sources.isEmpty else { showOperationMessage(L10n.text("剪貼簿裡沒有檔案")); return }
        let folder = directory
        if cleanupInstaller, sources.count == 1, let app = sources.first,
           folder.resolvingSymlinksInPath().path == DiskImageInstall.applicationsDirectory.resolvingSymlinksInPath().path,
           DiskImageInstall.canInstall(app) {
            installApplication(app, cleanupInstaller: true)
            return
        }
        updateFiles { try LocalFileOperations.copy(sources, into: folder) }
    }

    enum DropDestination: Equatable, Sendable {
        case folder(URL)
        case trash
        case tag(String)
    }

    func acceptFileDrop(into destination: DropDestination, copies: Bool,
                        load: (@escaping @MainActor ([URL]) -> Void) -> Void) -> Bool {
        guard let execute = fileHistory.reserve(from: self) else { return false }
        let droppedTag: FileTag? = if case .tag(let name) = destination { sidebar.tag(named: name) } else { nil }
        let fallbackColors = sidebar.tagColorsByName
        load { [fileHistory] urls in
            execute {
                guard !urls.isEmpty else { return .files(L10n.text("無法讀取拖放的檔案")) }
                return .files(await fileHistory.perform {
                    switch destination {
                    case .folder(let folder): try LocalFileOperations.drop(urls, into: folder, copies: copies)
                    case .trash: try LocalFileOperations.trash(urls)
                    case .tag(let name):
                        try LocalFileOperations.addTag(droppedTag ?? FileTag(name: name, color: .inferred(from: name)),
                                                       to: urls, fallbackColors: fallbackColors)
                    }
                })
            }
        }
        return true
    }

    func installSelectedApplication(_ app: URL, cleanupInstaller: Bool) {
        guard !entries(matching: [app]).isEmpty else { return }
        installApplication(app, cleanupInstaller: cleanupInstaller)
    }

    private func installApplication(_ app: URL, cleanupInstaller: Bool) {
        let origin = destination
        let applications = DiskImageInstall.applicationsDirectory
        runFileOperation { [fileHistory] in
            do {
                let outcome = try await Task.detached(priority: .userInitiated) {
                    try DiskImageInstall.install(app, into: applications, cleanup: cleanupInstaller)
                }.value
                fileHistory.record(outcome.reversals)
                return .installed(from: origin, into: applications, warning: outcome.warning)
            } catch {
                return .files(error.localizedDescription)
            }
        }
    }

    func compressItems(_ items: Set<URL>) {
        guard !showsTrash else { return }
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        updateFiles { try LocalFileOperations.compress(chosen) }
    }

    func duplicateItems(_ items: Set<URL>) {
        guard !showsTrash else { return }
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        updateFiles { try LocalFileOperations.duplicate(chosen) }
    }

    func trashItems(_ items: Set<URL>) {
        guard !showsTrash else { return }
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        updateFiles { try LocalFileOperations.trash(chosen) }
    }

    func canPutBack(_ items: Set<URL>, location: FileTrash = .current) -> Bool {
        guard showsTrash else { return false }
        let chosen = urls(for: items)
        return !chosen.isEmpty && chosen.allSatisfy { location.originalURL(for: $0) != nil }
    }

    func putBackItems(_ items: Set<URL>, location: FileTrash = .current) {
        guard showsTrash, let trashDirectory = sidebar.trashDirectory else { return }
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        updateFiles { try LocalFileOperations.putBack(chosen, from: trashDirectory, location: location) }
    }

    func requestDeleteImmediately(_ items: Set<URL>) {
        let chosen = Set(urls(for: items))
        guard !chosen.isEmpty, !isUpdatingFiles else { return }
        if let confirm = onConfirmDeleteImmediately {
            confirm(chosen)
        } else {
            deleteItemsImmediately(chosen)
        }
    }

    func deleteItemsImmediately(_ items: Set<URL>,
                                authorize: @escaping @Sendable (TrashRemovalRequest) throws -> Void = { try $0.removeWithAdministratorPrivileges() }) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        if showsTrash {
            emptyTrash(only: Set(chosen.map(\.lastPathComponent)), authorize: authorize)
            return
        }
        runDestructiveRemoval { progress in
            try LocalFileOperations.deleteImmediately(chosen, progress: progress)
        }
    }

    func emptyTrash(only selectedNames: Set<String>? = nil,
                    retrying request: TrashRemovalRequest? = nil,
                    authorize: @escaping @Sendable (TrashRemovalRequest) throws -> Void = { try $0.removeWithAdministratorPrivileges() }) {
        guard let directory = sidebar.trashDirectory else { return }
        runDestructiveRemoval { progress in
            try LocalFileOperations.emptyTrash(at: directory, only: selectedNames, retrying: request, authorize: authorize, progress: progress)
        }
    }

    func revealRemainingTrashItems() {
        guard let request = trashRecovery else { return }
        do {
            let urls = try request.remainingItems().map { request.directory.appendingPathComponent($0.name, isDirectory: false) }
            if urls.isEmpty { fileHistory.clearTrashFailure(); reload() }
            else { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        } catch {
            fileHistory.clearTrashFailure()
            reload()
            showOperationMessage(error.localizedDescription)
        }
    }

    func replayFileOperation(_ direction: FileOperationHistory.Direction) {
        guard fileHistory.canReplay(direction) else { return }
        runFileOperation { [fileHistory] in .files(await fileHistory.replay(direction)) }
    }

    private func runDestructiveRemoval(
        _ work: @escaping @Sendable (@escaping (TrashEmptyingProgress) -> Void) throws -> Void
    ) {
        guard let execute = fileHistory.reserve(from: self) else { return }
        let progress = FileOperationHistory.TrashProgress()
        fileHistory.trashProgress = progress
        execute {
            let (updates, continuation) = AsyncStream<TrashEmptyingProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let removal = Task.detached(priority: .userInitiated) {
                defer { continuation.finish() }
                var nextUpdate = ContinuousClock.now
                try work { update in
                    let now = ContinuousClock.now
                    if case .removing = update, now < nextUpdate { return }
                    continuation.yield(update)
                    nextUpdate = now + .milliseconds(50)
                }
            }
            for await update in updates { progress.current = update }
            do {
                try await removal.value
                return .emptiedTrash(nil, nil)
            } catch let error as LocalFileOperations.Failure {
                return .emptiedTrash(error.localizedDescription, error.trashRecovery)
            } catch {
                return .emptiedTrash(error.localizedDescription, nil)
            }
        }
    }

    func updateFiles(operation: @escaping @Sendable () throws -> [FileReversal]) {
        runFileOperation { [fileHistory] in .files(await fileHistory.perform(operation)) }
    }

    func runFileOperation(_ operation: @escaping FileOperationHistory.Operation) {
        fileHistory.reserve(from: self)?(operation)
    }
}
