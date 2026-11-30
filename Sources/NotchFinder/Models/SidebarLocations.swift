import AppKit
import Foundation
import Observation

struct BrowserLocation: Identifiable {
    enum Title {
        case localized(String)
        case literal(String)
    }

    let title: Title
    let symbol: String
    let url: URL

    var id: URL { url }
    var name: String {
        switch title {
        case .localized(let key): L10n.text(key)
        case .literal(let value): value
        }
    }
}

enum SidebarVolumeKind: String, CaseIterable {
    case internalDisks, externalDisks, servers

    var title: String {
        switch self {
        case .internalDisks: L10n.text("硬碟")
        case .externalDisks: L10n.text("外接磁碟")
        case .servers: L10n.text("連接的伺服器")
        }
    }

    var symbol: String { self == .servers ? "server.rack" : "externaldrive" }
}

@MainActor
@Observable
final class SidebarLocations {
    private struct MountedLocation {
        let kind: SidebarVolumeKind
        let location: BrowserLocation
        let canEject: Bool
    }

    @ObservationIgnored private let defaults: UserDefaults
    private let standardFavorites: [BrowserLocation]
    private let optionalFavoritePaths: Set<String>
    private let standardLocations: [BrowserLocation]
    let trashDirectory: URL?
    private var mounts: [MountedLocation] = []
    private(set) var isEjectingVolume = false
    private var favorites: [URL]
    private var order: [String]
    private var hidden: Set<String>
    private var enabledOptionalFavorites: Set<String>
    private var hiddenVolumeKinds: Set<String>
    @ObservationIgnored let tagEdits = SidebarTagEdits()
    private var systemTagEntries: [FinderTags.SystemTagEntry] = []
    private var discoveredTags: [FileTag] = []
    private var customTags: [FileTag]
    private var tagColorOverrides: [String: Int]
    private var hiddenTags: Set<String>
    private var enabledSystemHiddenTags: Set<String>
    private var deletedSystemTags: Set<String>
    var showsRecents: Bool { didSet { defaults.set(showsRecents, forKey: "showsSidebarRecents") } }
    var showsTags: Bool { didSet { defaults.set(showsTags, forKey: "showsSidebarTags") } }

    init(defaults: UserDefaults = .standard, trashDirectory: URL? = FileTrash.current.directory) {
        self.defaults = defaults
        let manager = FileManager.default
        self.trashDirectory = trashDirectory?.standardizedFileURL
        let home = manager.homeDirectoryForCurrentUser.standardizedFileURL
        let userFolders: [(FileManager.SearchPathDirectory, String, String, Bool)] = [
            (.desktopDirectory, "桌面", "menubar.dock.rectangle", true),
            (.documentDirectory, "文件", "doc", true),
            (.downloadsDirectory, "下載項目", "arrow.down.circle", true),
            (.moviesDirectory, "影片", "film", false),
            (.musicDirectory, "音樂", "music.note", false),
            (.picturesDirectory, "圖片", "photo", false)
        ]
        let builtIn = userFolders.compactMap { folder, titleKey, symbol, visible -> (BrowserLocation, Bool)? in
            guard let url = manager.urls(for: folder, in: .userDomainMask).first else { return nil }
            return (BrowserLocation(title: .localized(titleKey), symbol: symbol, url: url.standardizedFileURL), visible)
        }
        standardFavorites = [
            BrowserLocation(title: .localized("應用程式"), symbol: "app.dashed", url: DiskImageInstall.applicationsDirectory)
        ] + builtIn.map(\.0)
        optionalFavoritePaths = Set(builtIn.filter { !$0.1 }.map { $0.0.url.path })
        let cloudFolders = [
            ("iCloud 雲碟", home.appending(path: "Library/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)),
            ("雲端儲存空間", home.appending(path: "Library/CloudStorage", directoryHint: .isDirectory))
        ]
        var places = cloudFolders.compactMap { titleKey, url -> BrowserLocation? in
            var directory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else { return nil }
            return BrowserLocation(title: .localized(titleKey), symbol: "icloud", url: url.standardizedFileURL)
        }
        places.append(BrowserLocation(title: .localized("個人資料夾"), symbol: "house", url: home))
        if let trashDirectory {
            places.append(BrowserLocation(title: .localized("垃圾桶"), symbol: "trash", url: trashDirectory))
        }
        standardLocations = places
        favorites = (defaults.stringArray(forKey: "favoriteFolders") ?? [])
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        order = defaults.stringArray(forKey: "sidebarLocationOrder") ?? []
        hidden = Set(defaults.stringArray(forKey: "hiddenSidebarLocations") ?? [])
        enabledOptionalFavorites = Set(defaults.stringArray(forKey: "enabledOptionalSidebarFavorites") ?? [])
        hiddenVolumeKinds = Set(defaults.stringArray(forKey: "hiddenSidebarVolumeKinds") ?? [])
        customTags = defaults.data(forKey: "customFinderTags")
            .flatMap { try? JSONDecoder().decode([FileTag].self, from: $0) } ?? []
        tagColorOverrides = (defaults.dictionary(forKey: "finderTagColors") as? [String: Int]) ?? [:]
        hiddenTags = Set(defaults.stringArray(forKey: "hiddenSidebarTags") ?? [])
        enabledSystemHiddenTags = Set(defaults.stringArray(forKey: "enabledSidebarTags") ?? [])
        deletedSystemTags = Set(defaults.stringArray(forKey: "deletedFinderTags") ?? [])
        showsRecents = defaults.object(forKey: "showsSidebarRecents") as? Bool ?? true
        showsTags = defaults.object(forKey: "showsSidebarTags") as? Bool ?? true
        systemTagEntries = FinderTags.systemTags()
        refreshVolumes()
        if defaults == .standard {
            refreshDiscoveredTags()
        }
    }

    var items: [BrowserLocation] { favoriteItems + locationItems + mounts.map(\.location) }
    var builtInFavorites: [BrowserLocation] { standardFavorites }
    var locationItems: [BrowserLocation] { standardLocations }

    var favoriteItems: [BrowserLocation] {
        let locations = standardFavorites + favorites.filter { url in
            !standardLocations.contains { $0.url.path == url.path }
        }.map {
            BrowserLocation(title: $0.path == "/" ? .localized("根目錄") : .literal($0.lastPathComponent), symbol: "folder", url: $0)
        }
        let byPath = Dictionary(locations.map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        return (order.compactMap { byPath[$0] } + locations).filter { seen.insert($0.url.path).inserted }
    }

    var visibleFavorites: [BrowserLocation] { favoriteItems.filter(isVisible) }
    var visibleLocations: [BrowserLocation] {
        locationItems.filter(isVisible) + mounts.filter { isVisible($0.kind) }.map(\.location)
    }

    var allTags: [FileTag] {
        var seen: Set<String> = []
        var merged: [FileTag] = []
        for entry in systemTagEntries where !deletedSystemTags.contains(entry.tag.name) {
            if seen.insert(entry.tag.name).inserted {
                merged.append(resolvedTag(entry.tag))
            }
        }
        for custom in customTags where seen.insert(custom.name).inserted {
            merged.append(resolvedTag(custom))
        }
        for discovered in discoveredTags where !deletedSystemTags.contains(discovered.name) && seen.insert(discovered.name).inserted {
            merged.append(resolvedTag(discovered))
        }
        return merged
    }

    var tagColorsByName: [String: FinderTagColor] {
        Dictionary(allTags.map { ($0.name, $0.color) }, uniquingKeysWith: { first, _ in first })
    }

    var visibleTagItems: [FileTag] {
        guard showsTags else { return [] }
        return allTags.filter { isTagVisible($0.name) }
    }

    var visibleTags: [String] {
        visibleTagItems.map(\.name)
    }

    func tag(named name: String) -> FileTag {
        if let known = allTags.first(where: { $0.name == name }) { return known }
        if let raw = tagColorOverrides[name], let color = FinderTagColor(rawValue: raw) {
            return FileTag(name: name, color: color)
        }
        return FileTag(name: name, color: .inferred(from: name))
    }

    func isTagVisible(_ name: String) -> Bool {
        if hiddenTags.contains(name) { return false }
        if let systemEntry = systemTagEntries.first(where: { $0.tag.name == name }), !systemEntry.visibleInSidebar {
            return enabledSystemHiddenTags.contains(name)
        }
        return true
    }

    func setTagVisible(_ visible: Bool, for name: String) {
        if visible {
            hiddenTags.remove(name)
            enabledSystemHiddenTags.insert(name)
        } else {
            hiddenTags.insert(name)
            enabledSystemHiddenTags.remove(name)
        }
        defaults.set(hiddenTags.sorted(), forKey: "hiddenSidebarTags")
        defaults.set(enabledSystemHiddenTags.sorted(), forKey: "enabledSidebarTags")
    }

    @discardableResult
    func upsertTag(named rawName: String, color: FinderTagColor) throws -> FileTag {
        let name = try FinderTags.checkedTagName(rawName)
        deletedSystemTags.remove(name)
        hiddenTags.remove(name)
        enabledSystemHiddenTags.insert(name)
        tagColorOverrides[name] = color.rawValue
        if let index = customTags.firstIndex(where: { $0.name == name }) {
            customTags[index].color = color
        } else if !systemTagEntries.contains(where: { $0.tag.name == name }) {
            customTags.append(FileTag(name: name, color: color))
        }
        persistTagSettings()
        let tag = FileTag(name: name, color: color)
        tagEdits.catalogDidChange(name, replacement: tag)
        return tag
    }

    func setTagColor(_ color: FinderTagColor, for name: String) {
        tagColorOverrides[name] = color.rawValue
        if let index = customTags.firstIndex(where: { $0.name == name }) {
            customTags[index].color = color
        }
        persistTagSettings()
        tagEdits.catalogDidChange(name, replacement: FileTag(name: name, color: color))
    }

    @discardableResult
    func renameTag(_ oldName: String, to rawNewName: String, color: FinderTagColor? = nil) throws -> FileTag {
        let newName = try FinderTags.checkedTagName(rawNewName)
        let updated = FileTag(name: newName, color: color ?? tag(named: oldName).color)
        guard newName != oldName else {
            if let color { setTagColor(color, for: oldName) }
            return updated
        }

        if systemTagEntries.contains(where: { $0.tag.name == oldName }) {
            deletedSystemTags.insert(oldName)
        }
        deletedSystemTags.remove(newName)
        customTags.removeAll { $0.name == oldName || $0.name == newName }
        if !systemTagEntries.contains(where: { $0.tag.name == newName }) {
            customTags.append(updated)
        }
        tagColorOverrides.removeValue(forKey: oldName)
        tagColorOverrides[newName] = updated.color.rawValue
        let wasVisible = isTagVisible(oldName)
        hiddenTags.remove(oldName)
        enabledSystemHiddenTags.remove(oldName)
        if wasVisible {
            hiddenTags.remove(newName)
            enabledSystemHiddenTags.insert(newName)
        } else {
            hiddenTags.insert(newName)
        }
        discoveredTags.removeAll { $0.name == oldName }
        persistTagSettings()
        tagEdits.catalogDidChange(oldName, replacement: updated)
        return updated
    }

    func deleteTag(_ name: String) {
        if systemTagEntries.contains(where: { $0.tag.name == name }) {
            deletedSystemTags.insert(name)
        }
        customTags.removeAll { $0.name == name }
        discoveredTags.removeAll { $0.name == name }
        hiddenTags.remove(name)
        enabledSystemHiddenTags.remove(name)
        tagColorOverrides.removeValue(forKey: name)
        persistTagSettings()
        tagEdits.catalogDidChange(name, replacement: nil)
    }

    // Only restore the affected names. Other tags can be edited independently in Settings.
    func captureTags(named names: Set<String>) -> @MainActor () -> Void {
        let custom = customTags.enumerated().filter { names.contains($0.element.name) }
        let discovered = discoveredTags.enumerated().filter { names.contains($0.element.name) }
        let colors = tagColorOverrides.filter { names.contains($0.key) }
        let hidden = hiddenTags.intersection(names)
        let enabled = enabledSystemHiddenTags.intersection(names)
        let deleted = deletedSystemTags.intersection(names)
        return { [self] in
            customTags.removeAll { names.contains($0.name) }
            for (index, tag) in custom { customTags.insert(tag, at: min(index, customTags.count)) }
            discoveredTags.removeAll { names.contains($0.name) }
            for (index, tag) in discovered { discoveredTags.insert(tag, at: min(index, discoveredTags.count)) }
            for name in names { tagColorOverrides[name] = colors[name] }
            hiddenTags = hiddenTags.subtracting(names).union(hidden)
            enabledSystemHiddenTags = enabledSystemHiddenTags.subtracting(names).union(enabled)
            deletedSystemTags = deletedSystemTags.subtracting(names).union(deleted)
            persistTagSettings()
        }
    }

    func refreshDiscoveredTags() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = FinderTags.discoverSpotlightTags()
            Task { @MainActor [weak self] in
                self?.discoveredTags = found
            }
        }
    }

    private func resolvedTag(_ base: FileTag) -> FileTag {
        if let raw = tagColorOverrides[base.name], let color = FinderTagColor(rawValue: raw) {
            return FileTag(name: base.name, color: color)
        }
        return base
    }

    private func persistTagSettings() {
        if let data = try? JSONEncoder().encode(customTags) {
            defaults.set(data, forKey: "customFinderTags")
        }
        defaults.set(tagColorOverrides, forKey: "finderTagColors")
        defaults.set(hiddenTags.sorted(), forKey: "hiddenSidebarTags")
        defaults.set(enabledSystemHiddenTags.sorted(), forKey: "enabledSidebarTags")
        defaults.set(deletedSystemTags.sorted(), forKey: "deletedFinderTags")
    }

    func refreshVolumes() {
        let keys: Set<URLResourceKey> = [
            .volumeLocalizedNameKey, .volumeIsInternalKey, .volumeIsLocalKey,
            .volumeIsRemovableKey, .volumeIsEjectableKey
        ]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]) ?? []
        mounts = volumes.map { url in
            let values = try? url.resourceValues(forKeys: keys)
            let kind: SidebarVolumeKind
            if values?.volumeIsLocal == false { kind = .servers }
            else { kind = values?.volumeIsInternal == true || url.path == "/" ? .internalDisks : .externalDisks }
            let title = values?.volumeLocalizedName.map(BrowserLocation.Title.literal)
                ?? (url.path == "/" ? .localized("根目錄") : .literal(url.lastPathComponent))
            let location = BrowserLocation(title: title, symbol: kind.symbol, url: url.standardizedFileURL)
            // USB drives can report fixed media even though the entire device can be disconnected.
            let canEject = url.path != "/" && (values?.volumeIsInternal == false || values?.volumeIsLocal == false
                || values?.volumeIsRemovable == true || values?.volumeIsEjectable == true)
            return MountedLocation(kind: kind, location: location, canEject: canEject)
        }
    }

    func canEject(_ location: BrowserLocation) -> Bool {
        mounts.contains { $0.canEject && $0.location.id == location.id }
    }

    func eject(_ location: BrowserLocation) async throws {
        guard !isEjectingVolume, canEject(location) else { return }
        isEjectingVolume = true
        defer {
            refreshVolumes()
            isEjectingVolume = false
        }
        let volume = location.url
        try await Task.detached(priority: .userInitiated) {
            if try !DiskImageInstall.ejectMountedImage(at: volume) {
                try NSWorkspace.shared.unmountAndEjectDevice(at: volume)
            }
        }.value
    }

    func isVisible(_ location: BrowserLocation) -> Bool {
        let path = location.url.path
        return !hidden.contains(path) && (!optionalFavoritePaths.contains(path) || enabledOptionalFavorites.contains(path))
    }

    func setVisible(_ visible: Bool, for location: BrowserLocation) {
        let path = location.url.path
        if visible {
            hidden.remove(path)
            if optionalFavoritePaths.contains(path) { enabledOptionalFavorites.insert(path) }
        } else {
            hidden.insert(path)
            enabledOptionalFavorites.remove(path)
        }
        persistVisibility()
    }

    func isVisible(_ kind: SidebarVolumeKind) -> Bool { !hiddenVolumeKinds.contains(kind.rawValue) }

    func setVisible(_ visible: Bool, for kind: SidebarVolumeKind) {
        if visible { hiddenVolumeKinds.remove(kind.rawValue) }
        else { hiddenVolumeKinds.insert(kind.rawValue) }
        defaults.set(hiddenVolumeKinds.sorted(), forKey: "hiddenSidebarVolumeKinds")
    }

    func canRemove(_ location: BrowserLocation) -> Bool { !mounts.contains { $0.location.id == location.id } }

    private func persistVisibility() {
        defaults.set(hidden.sorted(), forKey: "hiddenSidebarLocations")
        defaults.set(enabledOptionalFavorites.sorted(), forKey: "enabledOptionalSidebarFavorites")
    }

    func insertFolders(_ urls: [URL], before anchor: URL?) {
        let paths = favoriteItems.map(\.url.path)
        let known = Set(paths)
        var inserted: Set<String> = []
        var moving: [String] = []
        var addedFavorites: [URL] = []

        for source in urls where source.isFileURL {
            let url = FileBrowser.canonicalFolderURL(source)
            let path = url.path
            let existsInSidebar = known.contains(path)
            guard (existsInSidebar || canFavorite(url)),
                  (existsInSidebar || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true),
                  inserted.insert(path).inserted else { continue }
            moving.append(path)
            if !existsInSidebar { addedFavorites.append(url) }
        }

        guard !moving.isEmpty else { return }
        let boundary = anchor.flatMap { paths.firstIndex(of: $0.path) } ?? paths.count
        let insertionIndex = paths.prefix(boundary).count { !inserted.contains($0) }
        var updatedOrder = paths.filter { !inserted.contains($0) }
        updatedOrder.insert(contentsOf: moving, at: insertionIndex)

        if !addedFavorites.isEmpty {
            favorites.append(contentsOf: addedFavorites)
            defaults.set(favorites.map(\.path), forKey: "favoriteFolders")
        }
        hidden.subtract(inserted)
        enabledOptionalFavorites.formUnion(inserted.intersection(optionalFavoritePaths))
        persistVisibility()
        if updatedOrder != order {
            order = updatedOrder
            defaults.set(order, forKey: "sidebarLocationOrder")
        }
    }

    func remove(_ location: BrowserLocation) {
        if canFavorite(location.url) {
            removeFavorite(location.url)
        } else {
            setVisible(false, for: location)
        }
    }

    func canFavorite(_ url: URL) -> Bool {
        !standardLocations.contains { $0.url.path == url.path } &&
        !standardFavorites.contains { $0.url.path == url.path }
    }

    func isFavorite(_ url: URL) -> Bool { favorites.contains(url) }

    func toggleFavorite(_ url: URL) {
        guard canFavorite(url) else { return }
        if isFavorite(url) {
            removeFavorite(url)
        } else {
            favorites.append(url)
            defaults.set(favorites.map(\.path), forKey: "favoriteFolders")
        }
    }

    private func removeFavorite(_ url: URL) {
        favorites.removeAll { $0 == url }
        order.removeAll { $0 == url.path }
        hidden.remove(url.path)
        defaults.set(order, forKey: "sidebarLocationOrder")
        defaults.set(hidden.sorted(), forKey: "hiddenSidebarLocations")
        defaults.set(favorites.map(\.path), forKey: "favoriteFolders")
    }
}
