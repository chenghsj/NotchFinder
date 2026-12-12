import AppKit
import UniformTypeIdentifiers

extension FileBrowser {
    // MARK: - Open With

    func loadCompatibleApplications(
        for items: Set<URL>,
        completion: @escaping @MainActor @Sendable ([CompatibleApplication]) -> Void
    ) -> Task<Void, Never>? {
        let chosen = urls(for: items)
        guard !showsTrash, let first = chosen.first else { completion([]); return nil }
        if let cached = recentCompatibleApplications, cached.urls == chosen, .now < cached.expires {
            completion(cached.apps)
            return nil
        }
        return Task.detached(priority: .userInitiated) { [weak self] in
            let apps = Self.lookupApplications(for: first, others: chosen.dropFirst())
            guard !Task.isCancelled else { return }
            // AppKit tracks a visible context menu in a nested run loop.
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated {
                    self?.recentCompatibleApplications = (chosen, .now + .seconds(5), apps)
                    completion(apps)
                }
            }
        }
    }

    private nonisolated static func lookupApplications(for first: URL, others: ArraySlice<URL>) -> [CompatibleApplication] {
        var candidates = NSWorkspace.shared.urlsForApplications(toOpen: first).map(\.standardizedFileURL)
        var commonDefault = NSWorkspace.shared.urlForApplication(toOpen: first)?.standardizedFileURL
        for item in others {
            guard !Task.isCancelled, !candidates.isEmpty else { return [] }
            let allowed = Set(NSWorkspace.shared.urlsForApplications(toOpen: item).map(\.standardizedFileURL))
            candidates.removeAll { !allowed.contains($0) }
            if let current = commonDefault, NSWorkspace.shared.urlForApplication(toOpen: item)?.standardizedFileURL != current {
                commonDefault = nil
            }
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

    struct TagSelection: Equatable, Sendable {
        let menu: [FileTag]
        let applied: [FileTag]
        let common: Set<String>
        let any: Set<String>

        init(tagsByItem: [[FileTag]], catalog: [FileTag]) {
            let colors = Dictionary(uniqueKeysWithValues: catalog.map { ($0.name, $0.color) })
            var seen: Set<String> = []
            var intersection: Set<String>?
            var applied: [FileTag] = []
            for tags in tagsByItem {
                let names = Set(tags.map(\.name))
                intersection = intersection?.intersection(names) ?? names
                for tag in tags where seen.insert(tag.name).inserted {
                    applied.append(FileTag(name: tag.name, color: colors[tag.name] ?? tag.color))
                }
            }
            self.applied = applied
            common = intersection ?? []
            any = seen
            menu = catalog + applied.filter { colors[$0.name] == nil }
        }

        static func read(for targets: [URL], catalog: [FileTag] = []) async throws -> Self {
            let worker = Task.detached(priority: .userInitiated) {
                let colors = Dictionary(uniqueKeysWithValues: catalog.map { ($0.name, $0.color) })
                let tags = try targets.map { url in
                    try Task.checkCancellation()
                    return FinderTags.readFileTags(at: url, fallbackColors: colors)
                }
                return Self(tagsByItem: tags, catalog: catalog)
            }
            return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        }
    }

    func setTag(_ tag: FileTag, applied: Bool, on targets: [URL]) {
        if applied {
            let colors = sidebar.tagColorsByName
            updateFiles { try LocalFileOperations.addTag(tag, to: targets, fallbackColors: colors) }
        } else {
            removeTag(named: tag.name, from: targets)
        }
    }

    func removeTag(named name: String, from targets: [URL]) {
        let fallbackColors = sidebar.tagColorsByName
        updateFiles { try LocalFileOperations.removeTag(named: name, from: targets, fallbackColors: fallbackColors) }
    }

    func clearTags(on targets: [URL]) {
        updateFiles { try LocalFileOperations.clearTags(on: targets) }
    }

    func createTag(named name: String, color: FinderTagColor, on targets: [URL]) throws {
        guard !isUpdatingFiles else { return }
        let tag = try sidebar.upsertTag(named: name, color: color)
        guard !targets.isEmpty else { return }
        let colors = sidebar.tagColorsByName
        updateFiles { try LocalFileOperations.addTag(tag, to: targets, fallbackColors: colors) }
    }

    func setSidebarTagColor(_ color: FinderTagColor, for tagName: String) {
        sidebar.tagEdits.apply(to: tagName, replacingWith: FileTag(name: tagName, color: color), from: self)
    }

    func deleteSidebarTag(_ tagName: String) {
        sidebar.tagEdits.apply(to: tagName, replacingWith: nil, from: self)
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

    var canPasteItems: Bool {
        guard isBrowsingFolder, !isUpdatingFiles else { return false }
        guard let trash = sidebar.trashDirectory?.resolvingSymlinksInPath() else { return true }
        let target = directory.resolvingSymlinksInPath()
        var relationship = FileManager.URLRelationship.other
        do {
            try FileManager.default.getRelationship(&relationship, ofDirectoryAt: trash, toItemAt: target)
            return relationship == .other
        } catch {
            return !target.pathComponents.starts(with: trash.pathComponents)
        }
    }

    func pasteItems(_ sources: [URL]? = nil, cleanupInstaller: Bool = false) {
        guard canPasteItems else { return }
        let sources = sources ?? ClipboardContents.fileURLs(from: .general)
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

    func finishFinderInstall(_ cleanup: FinderAppCopy.Cleanup) async {
        await fileHistory.performWhenAvailable(from: self) {
            let worker = Task.detached(priority: .utility) {
                cleanup.perform()
            }
            let outcome = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard let outcome else { return nil }
            fileHistory.record(outcome.reversals)
            if Task.isCancelled && outcome.reversals.isEmpty { return nil }
            return .finderCleanup(outcome.warning)
        }
    }

    func compressItems(_ items: Set<URL>) {
        guard !showsTrash else { return }
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        updateFiles { try LocalFileOperations.compress(chosen) }
    }

    func extractArchives(_ archives: [FileEntry]) {
        guard !archives.isEmpty else { return }
        let origin = destination
        let trashLocation = self.trashLocation
        let queued = isUpdatingFiles
        let targets = archives.map { entry in
            let identity = queued ? try? FileReversal.Identity(at: entry.url.resolvingSymlinksInPath()) : nil
            return (url: entry.url, name: entry.name, identity: identity)
        }
        fileHistory.enqueue(from: self) { [weak self, fileHistory] in
            let batch = await Task.detached(priority: .userInitiated) {
                var extractedURLs: [URL] = []
                var reversals: [FileReversal] = []
                var externalArchives: [(url: URL, name: String)] = []
                var errors: [String] = []

                for target in targets {
                    do {
                        if queued {
                            guard let identity = target.identity,
                                  try FileReversal.Identity(at: target.url.resolvingSymlinksInPath()) == identity else {
                                throw FileReversal.MissingItem(target.url)
                            }
                        }
                        switch try LocalFileOperations.extractArchive(target.url, trashLocation: trashLocation) {
                        case .extracted(let published, let reversal):
                            extractedURLs.append(published)
                            reversals.append(reversal)
                        case .requiresExternalApplication:
                            externalArchives.append((target.url, target.name))
                        }
                    } catch let error as LocalFileOperations.Failure {
                        reversals.append(contentsOf: error.reversals)
                        errors.append(error.localizedDescription)
                    } catch {
                        errors.append(L10n.text("無法解壓縮「%@」：%@", target.name, error.localizedDescription))
                    }
                }
                return (
                    extractedURLs: extractedURLs,
                    reversals: reversals,
                    externalArchives: externalArchives,
                    errors: errors
                )
            }.value

            fileHistory.record(batch.reversals)
            var errors = batch.errors
            for external in batch.externalArchives {
                let opened = self?.openExternalURL(external.url) ?? NSWorkspace.shared.open(external.url)
                if !opened {
                    errors.append(L10n.text("無法開啟「%@」", String(describing: external.name)))
                }
            }
            let message = errors.isEmpty ? nil : errors.joined(separator: "\n")
            return .extracted(from: origin, items: batch.extractedURLs, message: message)
        }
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
        guard !chosen.isEmpty else { return false }
        let origins = location.originIndex()
        return chosen.allSatisfy { origins.originalURL(for: $0) != nil }
    }

    func putBackItems(_ items: Set<URL>, location: FileTrash = .current) {
        guard showsTrash, let trashDirectory = sidebar.trashDirectory else { return }
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        updateFiles { try LocalFileOperations.putBack(chosen, from: trashDirectory, location: location) }
    }

    func requestDeleteImmediately(_ items: Set<URL>) {
        let chosen = urls(for: items)
        guard !chosen.isEmpty else { return }
        requestDeletion(.items(chosen))
    }

    func requestDeletion(_ selection: TrashRemovalRequest.Selection) {
        guard !isUpdatingFiles, let confirm = onConfirmDeletion else { return }
        let location = destination
        Task {
            do {
                let requests = try await Task.detached(priority: .userInitiated) { try selection.snapshot() }.value
                guard destination == location, !isUpdatingFiles, requests.contains(where: { !$0.items.isEmpty }) else { return }
                confirm(self, selection, requests)
            } catch {
                if destination == location { showOperationMessage(error.localizedDescription) }
            }
        }
    }

    func deleteConfirmed(_ requests: [TrashRemovalRequest]) {
        let trashDirectory = sidebar.trashDirectory
        runDestructiveRemoval { progress in
            try LocalFileOperations.deleteConfirmed(requests, trashDirectory: trashDirectory, progress: progress)
        }
    }

    func emptyTrash(retrying request: TrashRemovalRequest? = nil,
                    authorize: @escaping @Sendable (TrashRemovalRequest) throws -> Void = { try $0.removeWithAdministratorPrivileges() }) {
        guard let directory = sidebar.trashDirectory else { return }
        runDestructiveRemoval { progress in
            try LocalFileOperations.emptyTrash(at: directory, retrying: request, authorize: authorize, progress: progress)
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
