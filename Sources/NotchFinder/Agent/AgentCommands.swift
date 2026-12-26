import Foundation
import os

/// Runs agent commands through the same tabs, browser, and undo history as the panel.
@MainActor
final class AgentCommands {
    private static let defaultListLimit = 200

    private let controller: NotchController
    private let settings: NotchSettings
    private var tabs: BrowserTabs { controller.tabs }
    private var browser: FileBrowser { controller.browser }

    init(controller: NotchController, settings: NotchSettings) {
        self.controller = controller
        self.settings = settings
    }

    func respond(to data: Data) async -> Data {
        let response: AgentResponse
        do {
            response = try await run(JSONDecoder().decode(AgentRequest.self, from: data))
        } catch is DecodingError {
            response = .failure("Invalid request. Send {\"command\": NAME, \"paths\": [...], \"value\": TEXT} with a known command")
        } catch {
            response = .failure(error.localizedDescription, paths: (error as? AgentFailure)?.paths)
        }
        return response.encoded()
    }

    func run(_ request: AgentRequest) async throws -> AgentResponse {
        let paths = try (request.paths ?? []).map { path in
            guard path.hasPrefix("/") else { throw AgentFailure("Not an absolute path: \(path)") }
            return URL(filePath: path).standardizedFileURL
        }
        switch request.command {
        case .status:
            break
        case .list:
            return AgentResponse(listing: try await listing(limit: request.value))
        case .newFolder, .rename, .duplicate, .copy, .move, .trash, .compress, .addTag, .removeTag, .undo, .redo:
            return AgentResponse(paths: try await changeFiles(request, paths))
        default:
            // Navigating would discard the name or path being typed.
            guard browser.editing == nil else { throw AgentFailure("The user is typing in the panel. Try again later") }
            try await changeView(request, paths)
        }
        return AgentResponse(status: status)
    }

    // MARK: - State

    private var status: AgentResponse.Status {
        AgentResponse.Status(
            isPanelVisible: controller.isPanelVisible,
            isPinned: settings.panelPinned,
            showsClipboard: tabs.showsClipboard,
            location: location(of: browser),
            view: "\(browser.displayMode)",
            search: browser.filter,
            selection: browser.urls(for: browser.selection).map(\.path),
            tabs: tabs.items.enumerated().map { index, tab in
                AgentResponse.Tab(number: index + 1, isActive: tab.id == tabs.active.id, location: location(of: tab.browser))
            },
            isBusy: browser.isUpdatingFiles,
            canUndo: browser.fileHistory.canReplay(.undo),
            canRedo: browser.fileHistory.canReplay(.redo)
        )
    }

    private func location(of browser: FileBrowser) -> AgentResponse.Location {
        switch browser.destination {
        case .folder(let folder): .init(type: "folder", path: folder.path)
        case .recentItems: .init(type: "recents")
        case .tag(let name): .init(type: "tag", name: name)
        }
    }

    private func listing(limit: String?) async throws -> AgentResponse.Listing {
        let limit = try limit.map { text in
            guard let number = Int(text), number > 0 else { throw AgentFailure("LIMIT must be a positive number") }
            return number
        } ?? Self.defaultListLimit
        let browser = browser
        // A hidden panel stops watching its folder.
        if !controller.isPanelVisible || tabs.showsClipboard { browser.reload() }
        try await waitForContents(of: browser)
        let entries = browser.listing.entries
        return AgentResponse.Listing(location: location(of: browser), total: entries.count, items: entries.prefix(limit).map { entry in
            AgentResponse.Item(path: entry.url.path, name: entry.name, isFolder: entry.isFolder,
                               size: entry.fileSize < 0 ? nil : entry.fileSize,
                               modified: entry.modified == .distantPast ? nil : entry.modified,
                               tags: entry.tags.map(\.name))
        })
    }

    private func waitForContents(of browser: FileBrowser) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while browser.isLoading || browser.isFiltering {
            guard ContinuousClock.now < deadline else { throw AgentFailure("Timed out reading the current location") }
            try await Task.sleep(for: .milliseconds(15))
        }
        if let error = browser.readError { throw AgentFailure(error) }
    }

    // MARK: - Browsing

    private func changeView(_ request: AgentRequest, _ paths: [URL]) async throws {
        switch request.command {
        case .show: showPanel()
        case .hide: controller.hidePanel()
        case .pin:
            showPanel()
            guard controller.isPanelVisible else { throw AgentFailure("No display is available for the panel") }
            settings.panelPinned = true
        case .unpin: settings.panelPinned = false
        case .go:
            tabs.navigate(to: try folder(paths))
            try await waitForContents(of: browser)
        case .recents:
            tabs.showRecentItems()
            try await waitForContents(of: browser)
        case .tag:
            tabs.showTag(try value(request, "a tag name"))
            try await waitForContents(of: browser)
        case .back, .forward, .up:
            tabs.closeClipboard()
            switch request.command {
            case .back:
                guard browser.canGoBack else { throw AgentFailure("There is nothing to go back to") }
                tabs.goBack()
            case .forward:
                guard browser.canGoForward else { throw AgentFailure("There is nothing to go forward to") }
                tabs.goForward()
            default:
                guard browser.canGoUp else { throw AgentFailure("The current location has no enclosing folder") }
                tabs.goUp()
            }
            try await waitForContents(of: browser)
        case .search:
            tabs.closeClipboard()
            browser.filter = request.value ?? ""
            // Show the query without moving keyboard focus into the field.
            browser.search.restoreAfterTabSwitch()
            try await waitForContents(of: browser)
        case .view:
            let name = try value(request, "a view")
            guard let mode = FileDisplayMode.allCases.first(where: { "\($0)" == name }) else {
                throw AgentFailure("Unknown view: \(name). Use icons, list, columns, or gallery")
            }
            tabs.closeClipboard()
            browser.setDisplayMode(mode)
        case .select:
            guard !paths.isEmpty else { throw AgentFailure("Give at least one path") }
            try await select(paths)
        case .open:
            try await selectIfGiven(paths)
            let browser = browser
            browser.showOperationMessage(nil)
            browser.openItems(browser.selection)
            while browser.isUpdatingFiles { try await Task.sleep(for: .milliseconds(15)) }
            try await waitForContents(of: self.browser)
            if let error = browser.openError { throw AgentFailure(error) }
        case .preview:
            try await selectIfGiven(paths)
            showPanel()
            guard controller.isPanelVisible else { throw AgentFailure("No display is available for the panel") }
            // Opening the panel rereads the folder.
            try await waitForContents(of: browser)
            browser.showPreview(browser.selection)
        case .newTab:
            if paths.isEmpty { tabs.add() }
            else { tabs.addTab(at: try folder(paths)) }
        case .selectTab:
            tabs.select(try tab(request).id)
        case .closeTab:
            let tab = try tab(request)
            guard tabs.items.count > 1 else { throw AgentFailure("The last tab cannot be closed") }
            tabs.close(tab.id)
        default:
            assertionFailure("\(request.command) does not change the view")
        }
    }

    private func showPanel() {
        if !controller.isPanelVisible { controller.showPanel(takesKeyboard: false) }
    }

    private func selectIfGiven(_ paths: [URL]) async throws {
        if !paths.isEmpty { try await select(paths) }
        guard !tabs.showsClipboard, !browser.selection.isEmpty else { throw AgentFailure("Nothing is selected") }
    }

    private func select(_ paths: [URL]) async throws {
        try requireExisting(paths)
        let parents = Set(paths.map { $0.deletingLastPathComponent() })
        guard parents.count == 1, let parent = parents.first, !paths.contains(where: { $0.path == "/" }) else {
            throw AgentFailure("Select items from one folder at a time")
        }
        tabs.closeClipboard()
        let browser = browser
        browser.reveal(paths, in: parent)
        try await waitForContents(of: browser)
        let wanted = Set(paths.map(FileBrowser.canonicalSelectionPath))
        guard Set(browser.selection.map(FileBrowser.canonicalSelectionPath)) == wanted else {
            throw AgentFailure("Some items could not be selected. Hidden items must be shown in the panel first")
        }
    }

    private func value(_ request: AgentRequest, _ description: String) throws -> String {
        guard let value = request.value, !value.isEmpty else { throw AgentFailure("Give \(description)") }
        return value
    }

    private func tab(_ request: AgentRequest) throws -> BrowserTabs.Tab {
        guard let number = request.value.flatMap(Int.init), tabs.items.indices.contains(number - 1) else {
            throw AgentFailure("Give a tab number from 1 to \(tabs.items.count)")
        }
        return tabs.items[number - 1]
    }

    private func folder(_ paths: [URL]) throws -> URL {
        guard paths.count == 1, let url = paths.first else { throw AgentFailure("Give one folder") }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AgentFailure("Not a folder: \(url.path)")
        }
        return url
    }

    private func requireExisting(_ paths: [URL]) throws {
        for url in paths where (try? FileReversal.Identity(at: url)) == nil {
            throw AgentFailure("No such item: \(url.path)")
        }
    }

    // MARK: - Files

    private func changeFiles(_ request: AgentRequest, _ paths: [URL]) async throws -> [String]? {
        let browser = browser
        func items(_ urls: [URL], allowsTrash: Bool = false) throws -> [URL] {
            guard !urls.isEmpty else { throw AgentFailure("Give at least one path") }
            try requireExisting(urls)
            if !allowsTrash, let trashed = urls.first(where: { browser.isInTrash($0.deletingLastPathComponent()) }) {
                throw AgentFailure("Already in the Trash: \(trashed.path)")
            }
            return urls
        }
        func outsideTrash(_ folder: URL) throws -> URL {
            guard !browser.isInTrash(folder) else { throw AgentFailure("Use the trash command to put items in the Trash") }
            return folder
        }

        switch request.command {
        case .newFolder:
            guard paths.count == 1, let url = paths.first, url.path != "/" else { throw AgentFailure("Give one path") }
            let parent = try outsideTrash(try folder([url.deletingLastPathComponent()]))
            return try await perform { try LocalFileOperations.createFolder(named: url.lastPathComponent, in: parent) }
        case .rename:
            let name = try value(request, "a new name")
            guard paths.count == 1, let item = try items(paths).first else { throw AgentFailure("Give one path") }
            return try await perform { try LocalFileOperations.rename(item, to: name) }
        case .duplicate:
            let items = try items(paths)
            return try await perform { try LocalFileOperations.duplicate(items) }
        case .copy, .move:
            guard paths.count >= 2 else { throw AgentFailure("Give the items, then the destination folder") }
            let items = try items(Array(paths.dropLast()), allowsTrash: true)
            let destination = try outsideTrash(try folder([paths[paths.count - 1]]))
            if request.command == .copy {
                return try await perform { try LocalFileOperations.copy(items, into: destination) }
            }
            return try await perform { try LocalFileOperations.move(items, into: destination) }
        case .trash:
            let items = try items(paths)
            return try await perform { try LocalFileOperations.trash(items) }
        case .compress:
            let items = try items(paths)
            return try await perform { try LocalFileOperations.compress(items) }
        case .addTag:
            let tag = browser.sidebar.tag(named: try FinderTags.checkedTagName(value(request, "a tag name")))
            let items = try items(paths)
            let colors = browser.sidebar.tagColorsByName
            return try await perform { try LocalFileOperations.addTag(tag, to: items, fallbackColors: colors) }
        case .removeTag:
            let name = try value(request, "a tag name")
            let items = try items(paths)
            let colors = browser.sidebar.tagColorsByName
            return try await perform { try LocalFileOperations.removeTag(named: name, from: items, fallbackColors: colors) }
        case .undo: try await replay(.undo)
        case .redo: try await replay(.redo)
        default: assertionFailure("\(request.command) does not change files")
        }
        return nil
    }

    private func perform(_ operation: @escaping @Sendable () throws -> [FileReversal]) async throws -> [String] {
        let history = browser.fileHistory
        let changed = OSAllocatedUnfairLock(initialState: [String]())
        var failure: String?
        // Wait for an operation the user already started instead of failing.
        await history.performWhenAvailable(from: browser) {
            failure = await history.perform {
                func report(_ reversals: [FileReversal]) { changed.withLock { $0 = reversals.map(\.item.path) } }
                do {
                    let reversals = try operation()
                    report(reversals)
                    return reversals
                } catch let error as LocalFileOperations.Failure {
                    // Some items may have changed before another failed.
                    report(error.reversals)
                    throw error
                }
            }
            return .files(failure)
        }
        let paths = changed.withLock { $0 }
        if let failure { throw AgentFailure(failure, paths: paths) }
        return paths
    }

    private func replay(_ direction: FileOperationHistory.Direction) async throws {
        let history = browser.fileHistory
        var failure: String?
        await history.performWhenAvailable(from: browser) {
            guard history.canReplay(direction) else {
                failure = "There is nothing to \(direction)"
                return nil
            }
            failure = await history.replay(direction)
            return .files(failure)
        }
        if let failure { throw AgentFailure(failure) }
    }
}
