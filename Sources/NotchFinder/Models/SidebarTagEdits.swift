import Foundation

@MainActor
final class SidebarTagEdits {
    private let browsers = NSHashTable<FileBrowser>(options: [.weakMemory, .objectPointerPersonality])

    func register(_ browser: FileBrowser) { browsers.add(browser) }
    func unregister(_ browser: FileBrowser) { browsers.remove(browser) }

    func catalogDidChange(_ name: String, replacement: FileTag?) {
        for browser in browsers.allObjects {
            browser.sidebarTagDidChange(name, replacement: replacement)
        }
    }

    func apply(to name: String, replacingWith replacement: FileTag?, from origin: FileBrowser) {
        guard let execute = origin.fileHistory.reserve(from: origin) else { return }
        let localURLs = browsers.allObjects.flatMap { browser in
            browser.entries.map(\.url) + browser.expandedFolders.values.flatMap { $0.map(\.url) }
        }
        let sidebar = origin.sidebar
        let colors = sidebar.tagColorsByName
        execute {
            let indexed: [FileEntry]
            do {
                indexed = try await origin.contentSource.read(.tag(name), true)
            } catch {
                return .files(L10n.text("Spotlight 無法完成標籤搜尋：%@", error.localizedDescription))
            }
            var seen: Set<String> = []
            let targets = (localURLs + indexed.map(\.url)).filter { seen.insert($0.standardizedFileURL.path).inserted }
            let error = await origin.fileHistory.perform(updatingCatalog: {
                try self.updateCatalog(sidebar, name: name, replacement: replacement)
            }) {
                if let replacement {
                    try LocalFileOperations.replaceTag(named: name, with: replacement, on: targets, fallbackColors: colors)
                } else {
                    try LocalFileOperations.removeTag(named: name, from: targets, fallbackColors: colors)
                }
            }
            return .files(error)
        }
    }

    private func updateCatalog(_ sidebar: SidebarLocations, name: String, replacement: FileTag?) throws -> FileOperationHistory.CatalogReplay {
        let affectedNames = Set([name, replacement?.name].compactMap { $0 })
        let restoreOld = sidebar.captureTags(named: affectedNames)
        let original = sidebar.tag(named: name)
        let replacedExisting = replacement.map { tag in sidebar.allTags.contains { $0.name == tag.name } } ?? false
        let tabs = browsers.allObjects
        let oldNavigation = tabs.map(\.navigationState)
        if let replacement {
            try sidebar.renameTag(name, to: replacement.name, color: replacement.color)
        } else {
            sidebar.deleteTag(name)
        }
        let restoreNew = sidebar.captureTags(named: affectedNames)
        let changedTabs = NSMapTable<FileBrowser, NavigationChange>.weakToStrongObjects()
        for (tab, before) in zip(tabs, oldNavigation) where tab.navigationState != before {
            changedTabs.setObject(NavigationChange(before: before, after: tab.navigationState), forKey: tab)
        }
        return { [self] direction in
            let undo = direction == .undo
            if undo { restoreOld() } else { restoreNew() }
            for tab in browsers.allObjects {
                if let change = changedTabs.object(forKey: tab), tab.navigationState == (undo ? change.after : change.before) {
                    tab.restoreNavigation(undo ? change.before : change.after)
                } else if undo {
                    // A merged destination that existed before the rename still belongs to that tag.
                    let renamed = replacedExisting ? name : (replacement?.name ?? name)
                    tab.sidebarTagDidChange(renamed, replacement: original)
                } else {
                    tab.sidebarTagDidChange(name, replacement: replacement)
                }
            }
        }
    }

    private final class NavigationChange {
        let before: FileBrowser.NavigationState
        let after: FileBrowser.NavigationState

        init(before: FileBrowser.NavigationState, after: FileBrowser.NavigationState) {
            self.before = before
            self.after = after
        }
    }
}
