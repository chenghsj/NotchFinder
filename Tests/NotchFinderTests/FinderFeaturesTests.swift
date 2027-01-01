import AVFoundation
import AppKit
import Carbon
import Foundation
import SwiftUI
import Testing
@testable import NotchFinder

extension AppKitTests.FinderFeaturesTests {
    @Test func permanentRemovalForgetsOnlyDeletedTrashOrigins() throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let trash = try fixture.createFolder("Trash")
        let location = FileTrash.isolated(trash)
        func move(_ name: String) throws -> URL {
            let item = fixture.directory.appending(path: name)
            try Data([1]).write(to: item)
            return try location.move(item)
        }
        let removed = try move("removed")
        let kept = try move("kept")
        let removedKey = try #require(FileTrash.originKeys(for: removed))
        let keptKey = try #require(FileTrash.originKeys(for: kept))
        try LocalFileOperations.deleteConfirmed(LocalFileOperations.deletionRequests(for: [removed]), trashDirectory: trash)
        #expect(location.originIndex().originalURL(for: removed, keys: removedKey) == nil)
        #expect(location.originalURL(for: kept)?.lastPathComponent == "kept")
        let locked = try move("locked")
        try #require(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(locked.path, 0) }
        #expect(throws: LocalFileOperations.Failure.self) {
            try LocalFileOperations.emptyTrash(at: trash) { _ in throw CocoaError(.userCancelled) }
        }
        #expect(location.originIndex().originalURL(for: kept, keys: keptKey) == nil)
        #expect(location.originalURL(for: locked)?.lastPathComponent == "locked")
        try #require(chflags(locked.path, 0) == 0)
        try LocalFileOperations.emptyTrash(at: trash)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appending(path: ".notchfinder-trash-origins.plist").path))
    }

    @Test func subfolderMatchesAreLocatedRelativeToTheSearchedFolder() {
        let folder = URL(filePath: "/Users/someone/Project", directoryHint: .isDirectory)
        func location(_ path: String) -> String? {
            FileBrowser.relativeLocation(of: URL(filePath: path), in: folder)
        }
        #expect(location("/Users/someone/Project/notes.txt") == nil)
        #expect(location("/Users/someone/Project/Sources/notes.txt") == "Sources")
        #expect(location("/Users/someone/Project/Sources/Models/notes.txt") == "Sources/Models")
        #expect(location("/Users/someone/Projects/notes.txt") == "/Users/someone/Projects")
    }

    @Test func aliasesPointAtTheirOriginalsKeepExistingItemsAndUndo() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = try fixture.createFolder("Workspace")
        let trash = FileTrash.isolated(try fixture.createFolder("Trash"))
        let original = workspace.appending(path: "Notes.txt")
        try Data("hello".utf8).write(to: original)
        func target(of alias: URL) throws -> String {
            try URL(resolvingAliasFileAt: alias).resolvingSymlinksInPath().path
        }

        let history = FileOperationHistory()
        #expect(await history.perform { try LocalFileOperations.makeAliases([original], trashLocation: trash) } == nil)
        let alias = workspace.appending(path: L10n.text("%@ 的替身", "Notes"))
        #expect(try target(of: alias) == original.resolvingSymlinksInPath().path)

        // A second alias keeps the first one.
        #expect(await history.perform { try LocalFileOperations.makeAliases([original], trashLocation: trash) } == nil)
        let second = workspace.appending(path: L10n.text("%@ 的替身", "Notes") + " 2")
        #expect(try target(of: second) == original.resolvingSymlinksInPath().path)
        #expect(try target(of: alias) == original.resolvingSymlinksInPath().path)

        #expect(await history.replay(.undo) == nil)
        #expect(!FileManager.default.fileExists(atPath: second.path))
        #expect(FileManager.default.fileExists(atPath: alias.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.path).allSatisfy { !$0.hasPrefix(".notchfinder") })
    }

    @Test func numberedRenameKeepsExtensionsSkipsTakenNamesAndUndoes() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = try fixture.createFolder("Workspace")
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: workspace.path).sorted() }
        let photo = workspace.appending(path: "IMG_2.png")
        let notes = workspace.appending(path: "notes.txt")
        let folder = workspace.appending(path: "Folder", directoryHint: .isDirectory)
        try Data([1]).write(to: photo)
        try Data([2]).write(to: notes)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        // Not selected, and already holds the second number for .txt files.
        try Data([3]).write(to: workspace.appending(path: "Trip 2.txt"))

        let history = FileOperationHistory()
        #expect(await history.perform { try LocalFileOperations.renameNumbered([photo, notes, folder], to: "Trip") } == nil)
        #expect(try names() == ["Trip 1.png", "Trip 2.txt", "Trip 3.txt", "Trip 4"])
        #expect(try Data(contentsOf: workspace.appending(path: "Trip 2.txt")) == Data([3]))
        #expect(try Data(contentsOf: workspace.appending(path: "Trip 3.txt")) == Data([2]))

        #expect(await history.replay(.undo) == nil)
        #expect(try names() == ["Folder", "IMG_2.png", "Trip 2.txt", "notes.txt"])
        #expect(throws: LocalFileOperations.Failure.self) { try LocalFileOperations.renameNumbered([photo], to: "a/b") }
    }

    @Test func duplicateTagsPutBackAndDeleteImmediatelySupportUndoRedoAndTrashIsolation() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = try fixture.createFolder("Workspace")
        let trashDir = try fixture.createFolder("Trash")
        let isolatedTrash = FileTrash.isolated(trashDir)
        let original = workspace.appending(path: "Notes.txt")
        let keepInTrash = trashDir.appending(path: "Keep.txt")
        try Data("hello".utf8).write(to: original)
        try Data("keep".utf8).write(to: keepInTrash)

        let history = FileOperationHistory()
        // 1. Duplicate + Undo/Redo
        #expect(await history.perform { try LocalFileOperations.duplicate([original], trashLocation: isolatedTrash) } == nil)
        let duplicateURL = workspace.appending(path: "Notes 2.txt")
        #expect(try Data(contentsOf: duplicateURL) == Data("hello".utf8))
        #expect(await history.replay(.undo) == nil)
        #expect(!FileManager.default.fileExists(atPath: duplicateURL.path))
        #expect(await history.replay(.redo) == nil)
        #expect(FileManager.default.fileExists(atPath: duplicateURL.path))

        // 2. Finder Tags add + clear + Undo/Redo
        #expect(await history.perform { try LocalFileOperations.addTag(FileTag(name: "Work", color: .none), to: [original, duplicateURL]) } == nil)
        #expect(try await FileBrowser.TagSelection.read(for: [original, duplicateURL]).common == ["Work"])
        #expect(await history.perform { try LocalFileOperations.clearTags(on: [original]) } == nil)
        #expect(try await FileBrowser.TagSelection.read(for: [original]).any.isEmpty)
        #expect(try await FileBrowser.TagSelection.read(for: [duplicateURL]).common == ["Work"])
        #expect(await history.replay(.undo) == nil)
        #expect(try await FileBrowser.TagSelection.read(for: [original, duplicateURL]).common == ["Work"])

        // 3. Trash origin tracking + Put Back + Undo/Redo
        let trashedDuplicate = try isolatedTrash.move(duplicateURL)
        #expect(!FileManager.default.fileExists(atPath: duplicateURL.path))
        #expect(isolatedTrash.originalURL(for: trashedDuplicate)?.standardizedFileURL == duplicateURL.standardizedFileURL)
        #expect(isolatedTrash.originalURL(for: keepInTrash) == nil)

        #expect(await history.perform {
            try LocalFileOperations.putBack([trashedDuplicate], from: trashDir, location: isolatedTrash)
        } == nil)
        #expect(FileManager.default.fileExists(atPath: duplicateURL.path))
        #expect(!FileManager.default.fileExists(atPath: trashedDuplicate.path))
        #expect(await history.replay(.undo) == nil)
        #expect(!FileManager.default.fileExists(atPath: duplicateURL.path))
        #expect(await history.replay(.redo) == nil)
        #expect(FileManager.default.fileExists(atPath: duplicateURL.path))

        // 4. Delete Immediately in Trash removes only selected items, and in folders removes trees
        let settings = NotchSettings(defaults: fixture.defaults)
        let sidebar = SidebarLocations(defaults: fixture.defaults, trashDirectory: trashDir)
        let browser = FileBrowser(initialDirectory: trashDir, sidebar: sidebar, settings: settings, fileHistory: history)
        let doomedInTrash = trashDir.appending(path: "Doomed.txt")
        try Data("bye".utf8).write(to: doomedInTrash)
        browser.reload()
        try await waitUntil { browser.entries.count == 2 }
        let doomedEntry = try #require(browser.entries.first { $0.name == "Doomed.txt" })
        browser.onConfirmDeletion = { origin, _, requests in origin.deleteConfirmed(requests) }
        browser.requestDeleteImmediately([doomedEntry.id])
        try await waitUntil { !FileManager.default.fileExists(atPath: doomedInTrash.path) && !browser.isUpdatingFiles }
        #expect(!FileManager.default.fileExists(atPath: doomedInTrash.path))
        #expect(FileManager.default.fileExists(atPath: keepInTrash.path))

        let nestedFolder = try fixture.createFolder("NestedDelete")
        try Data("leaf".utf8).write(to: nestedFolder.appending(path: "Leaf.txt"))
        try LocalFileOperations.deleteConfirmed(LocalFileOperations.deletionRequests(for: [nestedFolder]))
        #expect(!FileManager.default.fileExists(atPath: nestedFolder.path))
    }

    @Test func pastingBesideAnItemOfTheSameNameKeepsBoth() throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let source = fixture.directory.appending(path: "Note.txt")
        try Data("original".utf8).write(to: source)

        let copy = try #require(LocalFileOperations.copy([source], into: fixture.directory).first?.item)
        #expect(copy.lastPathComponent == "Note 2.txt")
        #expect(try Data(contentsOf: copy) == Data("original".utf8))

        let target = try fixture.createFolder("Target")
        let existing = target.appending(path: "Note.txt")
        try Data("keep".utf8).write(to: existing)
        let second = try #require(LocalFileOperations.copy([source], into: target).first?.item)
        #expect(second.lastPathComponent == "Note 2.txt")
        #expect(try Data(contentsOf: existing) == Data("keep".utf8))
    }

    @Test func leavingAFolderSelectsItAndArrowKeysMoveTheIconSelection() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let inner = try fixture.createFolder("B").appending(path: "Inner", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
        for name in ["A", "C", "D", "E"] { _ = try fixture.createFolder(name) }
        let settings = NotchSettings(defaults: fixture.defaults)
        let browser = FileBrowser(initialDirectory: inner, settings: settings)
        browser.setContentActive(true, revalidation: .immediately)
        try await waitUntil { !browser.isLoading }

        let reveals = browser.selectionRevealGeneration
        browser.navigate(to: fixture.directory)
        try await waitUntil { !browser.selection.isEmpty }
        #expect(browser.selection.map(\.lastPathComponent) == ["B"])
        #expect(browser.selectionRevealGeneration != reveals)
        browser.goBack()
        try await waitUntil { !browser.isLoading }
        browser.goUp()
        try await waitUntil { !browser.selection.isEmpty }
        #expect(browser.selection.map(\.lastPathComponent) == ["Inner"])

        browser.navigate(to: fixture.directory)
        try await waitUntil { !browser.selection.isEmpty }
        browser.setDisplayMode(.icons)
        browser.iconGridColumns = 2
        func selected() -> [String] { browser.selection.map(\.lastPathComponent) }
        #expect(browser.moveIconSelection(columns: 0, rows: 1) && selected() == ["D"])
        #expect(browser.moveIconSelection(columns: 0, rows: 1) && selected() == ["E"])
        #expect(browser.moveIconSelection(columns: 0, rows: 1) && selected() == ["E"])
        #expect(browser.moveIconSelection(columns: -1, rows: 0) && selected() == ["D"])
        #expect(browser.moveIconSelection(columns: 0, rows: -1) && selected() == ["B"])
        #expect(browser.moveIconSelection(columns: 0, rows: -1) && selected() == ["B"])
        browser.selectItems([])
        #expect(browser.moveIconSelection(columns: 1, rows: 0) && selected() == ["A"])
    }

    @Test func shiftClickExtendsFromTheItemTheArrowKeysSelected() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        for name in ["A", "B", "C", "D", "E"] { _ = try fixture.createFolder(name) }
        let browser = FileBrowser(initialDirectory: fixture.directory, settings: NotchSettings(defaults: fixture.defaults))
        browser.setDisplayMode(.icons)
        browser.iconGridColumns = 5
        browser.reload()
        try await waitUntil { browser.entries.count == 5 }
        var anchor: URL?
        func click(_ name: String, _ modifiers: NSEvent.ModifierFlags = []) throws -> [String] {
            let item = try #require(browser.entries.first { $0.name == name }).id
            browser.selectItems(FileTiles.selection(clicking: item, modifiers: modifiers, in: browser.listing.entries,
                                                    current: browser.selection, anchor: &anchor))
            return browser.selection.map(\.lastPathComponent).sorted()
        }

        #expect(try click("A") == ["A"])
        #expect(browser.moveIconSelection(columns: 1, rows: 0) && browser.moveIconSelection(columns: 1, rows: 0))
        #expect(try click("E", .shift) == ["C", "D", "E"])
        // Further Shift-clicks keep the same starting point, in both directions.
        #expect(try click("D", .shift) == ["C", "D"])
        #expect(try click("A", .shift) == ["A", "B", "C"])
        #expect(try click("E", .command) == ["A", "B", "C", "E"])
        #expect(try click("D", [.command, .shift]) == ["A", "B", "C", "D", "E"])
        #expect(try click("B", .command) == ["A", "C", "D", "E"])
    }

    @Test func reloadingDropsStaleSubfolderMatchesAndWaitsForTheIndex() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let folder = try fixture.createFolder("Sub")
        let old = folder.appending(path: "report-old.txt"), new = folder.appending(path: "report-new.txt")
        let kept = folder.appending(path: "report-kept.txt")
        for file in [old, kept] { try Data([1]).write(to: file) }
        let index = SearchIndex([old, kept])
        var source = BrowserContentRefresh.Source.live
        source.searchNames = { _, _ in try await index.search() }
        let settings = NotchSettings(defaults: fixture.defaults)
        settings.searchesSubfolders = true
        let browser = FileBrowser(initialDirectory: fixture.directory, settings: settings, contentSource: source)
        browser.reload()
        try await waitUntil { browser.entries.count == 1 }
        browser.filter = "report"
        func names() -> Set<String> { Set(browser.displayedEntries.map(\.url.lastPathComponent)) }
        try await waitUntil { names() == ["report-old.txt", "report-kept.txt"] }

        // Spotlight still answers with the old name right after a rename in the panel.
        browser.beginEditing(.rename(old))
        browser.editText = "report-new.txt"
        browser.commitEditing()
        try await waitUntil { names() == ["report-kept.txt"] }
        await index.update([new, kept])
        try await waitUntil { names() == ["report-new.txt", "report-kept.txt"] }

        // A search that fails keeps what is still there, and reloading tries again.
        await index.update(nil)
        try FileManager.default.removeItem(at: kept)
        browser.reload()
        try await waitUntil { names() == ["report-new.txt"] }
        try Data([1]).write(to: kept)
        await index.update([new, kept])
        browser.reload()
        try await waitUntil { names() == ["report-new.txt", "report-kept.txt"] }
    }

    @Test func undoingTagChangesKeepsTagsEditedElsewhere() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let file = fixture.directory.appending(path: "Tagged.txt")
        try Data([1]).write(to: file)
        let client = FileTag(name: "Client", color: .none), todo = FileTag(name: "Todo", color: .none)
        let urgent = FileTag(name: "Urgent", color: .red)
        func tags() -> Set<FileTag> { Set(FinderTags.readFileTags(at: file)) }
        func check(from original: [FileTag], _ change: @escaping @Sendable () throws -> [FileReversal],
                   elsewhere: [FileTag], undone: Set<FileTag>, redone: Set<FileTag>) async throws {
            let history = FileOperationHistory()
            try FinderTags.writeFileTags(original, to: file)
            _ = await history.perform(change)
            try FinderTags.writeFileTags(elsewhere, to: file)
            _ = await history.replay(.undo)
            #expect(tags() == undone)
            _ = await history.replay(.redo)
            #expect(tags() == redone)
            _ = await history.replay(.undo)
            #expect(tags() == undone)
        }
        // Another app adds Client after the change in the panel.
        try await check(from: [], { try LocalFileOperations.addTag(todo, to: [file]) },
                        elsewhere: [todo, client], undone: [client], redone: [client, todo])
        try await check(from: [todo], { try LocalFileOperations.removeTag(named: "Todo", from: [file]) },
                        elsewhere: [client], undone: [client, todo], redone: [client])
        try await check(from: [todo, urgent], { try LocalFileOperations.clearTags(on: [file]) },
                        elsewhere: [client], undone: [client, todo, urgent], redone: [client])
        // With nothing edited elsewhere, the exact earlier tags return.
        try await check(from: [urgent, todo], { try LocalFileOperations.clearTags(on: [file]) },
                        elsewhere: [], undone: [urgent, todo], redone: [])
    }

    @Test func changedTagColorsMergeByName() {
        let red = FileTag(name: "Work", color: .red), blue = FileTag(name: "Work", color: .blue)
        let green = FileTag(name: "Work", color: .green), other = FileTag(name: "Other", color: .none)
        #expect(FinderTags.replacing([blue], with: [red], in: [blue, other]) == [red, other])
        // A color picked elsewhere since then stays.
        #expect(FinderTags.replacing([blue], with: [red], in: [green, other]) == [green, other])
        #expect(FinderTags.replacing([red], with: [], in: [other]) == [other])
    }

    @Test func subfolderMatchInsideAnExpandedFolderIsListedOnce() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let folder = try fixture.createFolder("Report")
        let inner = folder.appending(path: "Report Archive", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        for parent in [(folder, "Report.txt"), (inner, "Report deep.txt")] { try Data([1]).write(to: parent.0.appending(path: parent.1)) }
        // Read the folders for the same URLs as in the list.
        let found = try await FileBrowser.readContents(of: folder, includeHidden: false)
            + FileBrowser.readContents(of: inner, includeHidden: false)
        let index = SearchIndex(found.map(\.url))
        var source = BrowserContentRefresh.Source.live
        source.searchNames = { _, _ in try await index.search() }
        let settings = NotchSettings(defaults: fixture.defaults)
        settings.searchesSubfolders = true
        let browser = FileBrowser(initialDirectory: fixture.directory, settings: settings, contentSource: source)
        browser.reload()
        try await waitUntil { browser.entries.count == 1 }
        browser.setDisplayMode(.list)
        browser.filter = "Report"
        try await waitUntil { browser.displayedEntries.count == 4 }
        func entry(_ name: String) throws -> FileEntry {
            try #require(browser.displayedEntries.first { $0.url.lastPathComponent == name })
        }
        func names(_ entries: [FileEntry]) -> [String] { entries.map(\.url.lastPathComponent).sorted() }

        // A folder found in a subfolder expands too, and stays expanded through a refresh.
        let archive = try entry("Report Archive")
        browser.toggleExpansion(of: archive, animateLayout: false)
        try await waitUntil { browser.expandedFolders[archive.id]?.count == 1 }
        browser.reload()
        try await waitUntil { !browser.isLoading }
        #expect(browser.isExpandedInList(archive.url))
        #expect(names(browser.listing.entries) == ["Report", "Report Archive", "Report deep.txt", "Report.txt"])

        let report = try entry("Report")
        browser.toggleExpansion(of: report, animateLayout: false)
        try await waitUntil { browser.expandedFolders[report.id]?.count == 2 }
        #expect(names(browser.listing.entries) == ["Report", "Report Archive", "Report deep.txt", "Report.txt"])
        let child = try entry("Report.txt")
        #expect(browser.listing.depth(of: child.id) == 1)
        #expect(browser.urls(for: [child.id]).count == 1)

        browser.setDisplayMode(.columns)
        browser.selectColumnItems([report.id], in: nil)
        #expect(browser.urls(for: [child.id]).count == 1)
    }

    @Test func pasteShortcutFollowsTheKeyboardLayout() throws {
        func pasteKey(_ id: String) throws -> CGKeyCode? {
            let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout." + id] as CFDictionary
            let sources = try #require(TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])
            let source = try #require(sources.first, "\(id)")
            let layout = try #require(TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData))
            return ClipboardPaste.pasteKey(in: Unmanaged<CFData>.fromOpaque(layout).takeUnretainedValue() as Data)
        }
        #expect(try pasteKey("US") == CGKeyCode(kVK_ANSI_V))
        // This layout switches to QWERTY while ⌘ is down.
        #expect(try pasteKey("DVORAK-QWERTYCMD") == CGKeyCode(kVK_ANSI_V))
        #expect(try pasteKey("Dvorak") == CGKeyCode(kVK_ANSI_Period))
        #expect(try pasteKey("Turkish") == CGKeyCode(kVK_ANSI_C))
        #expect(try pasteKey("Russian") == CGKeyCode(kVK_ANSI_V))
        #expect(try pasteKey("Turkmen") == nil)
    }

    @Test func sliderNameFollowsTheInterfaceLanguage() throws {
        func slider(_ title: String) -> NativeSlider { NativeSlider(title: title, value: .constant(1), bounds: 0...2) }
        let host = NSHostingView(rootView: slider("Icon Size"))
        host.layoutSubtreeIfNeeded()
        func find(in view: NSView) -> NSSlider? { view as? NSSlider ?? view.subviews.lazy.compactMap(find(in:)).first }
        let native = try #require(find(in: host))
        #expect(native.accessibilityLabel() == "Icon Size")
        host.rootView = slider("アイコンサイズ")
        host.layoutSubtreeIfNeeded()
        #expect(find(in: host) === native)
        #expect(native.accessibilityLabel() == "アイコンサイズ")
    }

    @Test func foldersOpenInNewTabsAndCommandDigitsSwitchTheView() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        for name in ["First", "Second"] { _ = try fixture.createFolder(name) }
        try Data([1]).write(to: fixture.directory.appending(path: "Note.txt"))
        let settings = NotchSettings(defaults: fixture.defaults)
        let clipboard = ClipboardHistory(defaults: fixture.defaults, storageURL: fixture.directory.appending(path: "clipboard.plist"))
        let tabs = BrowserTabs(initialDirectory: fixture.directory, settings: settings, clipboardHistory: clipboard)
        let browser = tabs.active.browser
        tabs.setPanelVisible(true)
        try await waitUntil { browser.entries.count == 3 }
        // Entries carry the URLs the folder listing returned.
        func listed(_ name: String) throws -> URL {
            try #require(browser.entries.first { $0.url.lastPathComponent == name }).id
        }
        let (first, second, file) = (try listed("First"), try listed("Second"), try listed("Note.txt"))

        #expect(!browser.canOpenInNewTabs([]) && !browser.canOpenInNewTabs([file]) && !browser.canOpenInNewTabs([first, file]))
        browser.openInNewTabs([first, file])
        #expect(tabs.items.count == 1)
        #expect(browser.canOpenInNewTabs([first, second]))
        browser.openInNewTabs([first])
        #expect(tabs.items.count == 2 && tabs.active.browser !== browser)
        #expect(tabs.active.browser.directory.lastPathComponent == "First")
        #expect(browser.directory == FileBrowser.canonicalFolderURL(fixture.directory))
        tabs.active.browser.openInNewTabs([])
        #expect(tabs.items.count == 2)

        let shortcuts = PanelShortcuts(defaults: fixture.defaults)
        let modes: [(String, UInt16, FileDisplayMode)] = [("1", 18, .icons), ("2", 19, .list), ("3", 20, .columns), ("4", 21, .gallery)]
        for (character, keyCode, mode) in modes {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                      timestamp: 0, windowNumber: 0, context: nil, characters: character,
                                                      charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
            let command = try #require(shortcuts.command(for: event))
            #expect(command.displayMode == mode && !command.title.isEmpty)
        }
        #expect(PanelCommand.open.displayMode == nil)
    }

    @Test func movingClipboardItemsHereRelocatesThemAndSupportsUndo() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let origin = try fixture.createFolder("Origin")
        let target = try fixture.createFolder("Target")
        let note = origin.appending(path: "Note.txt")
        let blocked = origin.appending(path: "Blocked.txt")
        try Data("note".utf8).write(to: note)
        try Data("blocked".utf8).write(to: blocked)
        try Data("keep".utf8).write(to: target.appending(path: "Blocked.txt"))

        #expect(try LocalFileOperations.move([note], into: origin).isEmpty)
        #expect(throws: LocalFileOperations.Failure.self) { try LocalFileOperations.move([origin], into: origin) }
        #expect(throws: LocalFileOperations.Failure.self) { try LocalFileOperations.move([blocked], into: target) }
        #expect(try Data(contentsOf: target.appending(path: "Blocked.txt")) == Data("keep".utf8))
        #expect(FileManager.default.fileExists(atPath: blocked.path))

        let browser = FileBrowser(initialDirectory: target, settings: NotchSettings(defaults: fixture.defaults))
        browser.moveItemsHere([note])
        try await waitUntil { !browser.isUpdatingFiles }
        #expect(!FileManager.default.fileExists(atPath: note.path))
        #expect(try Data(contentsOf: target.appending(path: "Note.txt")) == Data("note".utf8))
        browser.replayFileOperation(.undo)
        try await waitUntil { !browser.isUpdatingFiles }
        #expect(try Data(contentsOf: note) == Data("note".utf8))
        #expect(!FileManager.default.fileExists(atPath: target.appending(path: "Note.txt").path))

        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option],
                                                  timestamp: 0, windowNumber: 0, context: nil, characters: "v",
                                                  charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
        #expect(PanelShortcuts(defaults: fixture.defaults).command(for: event) == .moveHere)
    }

    @Test func sortSelectionResetsTableSortAndFileInfoSkipsSymlinks() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let settings = NotchSettings(defaults: fixture.defaults)
        var notifications = 0
        settings.filePresentationDidChange = { notifications += 1 }
        settings.foldersFirst = false
        #expect(notifications == 1)

        let browser = FileBrowser(initialDirectory: fixture.directory, settings: settings)
        browser.setTableSortOrder([KeyPathComparator(\.fileSize, order: .forward)])
        #expect(!browser.tableSortOrder.isEmpty)
        browser.selectSort(.name)
        #expect(browser.tableSortOrder.isEmpty)

        let sub = try fixture.createFolder("InfoFolder")
        let payload = sub.appending(path: "Data.bin")
        try Data(repeating: 0xAA, count: 1024).write(to: payload)
        let loop = sub.appending(path: "Loop")
        try FileManager.default.createSymbolicLink(at: loop, withDestinationURL: sub)

        let singleMeta = FileInfoView.readMetadata(for: [payload], includeOriginalPath: false)
        #expect(singleMeta.directBytes == 1024)
        let folderSize = FileInfoView.computeTotalSize(of: [sub])
        #expect(folderSize.isComplete)
        #expect(folderSize.bytes == 1024)
        #expect(folderSize.itemCount == 3)
    }

    @Test func fileDragOverNotchTriggerOpensPanelWhileWindowDragStaysHidden() {
        func sample(_ now: TimeInterval, trigger: Bool, mouseDown: Bool, draggingFiles: Bool) -> PanelVisibility.Sample {
            .init(now: now, insideTrigger: trigger, insideAnyTrigger: trigger, insidePanel: false,
                  mouseDown: mouseDown, draggingFiles: draggingFiles, trackingEvents: false,
                  resizing: false, editing: false, previewVisible: false, automaticHide: true,
                  showDelay: 0.15, hideDelay: 0.24)
        }

        var visibility = PanelVisibility()
        // Window / text drag with mouse down should not open the panel.
        #expect(visibility.update(sample(1.0, trigger: true, mouseDown: true, draggingFiles: false)) { false } == nil)
        #expect(visibility.update(sample(1.3, trigger: true, mouseDown: true, draggingFiles: false)) { false } == nil)

        // File drag over the trigger opens after showDelay and stays open until mouse release + hideDelay.
        #expect(visibility.update(sample(2.0, trigger: true, mouseDown: true, draggingFiles: true)) { false } == nil)
        #expect(visibility.update(sample(2.2, trigger: true, mouseDown: true, draggingFiles: true)) { false } == .show)
        visibility.didShow(manually: false)
        #expect(visibility.update(sample(2.5, trigger: false, mouseDown: true, draggingFiles: true)) { false } == nil)
        #expect(visibility.update(sample(2.6, trigger: false, mouseDown: false, draggingFiles: false)) { false } == nil)
        #expect(visibility.update(sample(2.9, trigger: false, mouseDown: false, draggingFiles: false)) { false } == .hide(suppressUntilExit: false))
    }

    @Test func finderTagsSyncSystemColorsSupportCustomColoredTagsDropAndFilter() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        fixture.defaults.set(["", "紅色", "橙色", "黃色", "綠色", "藍色", "紫色", "灰色"], forKey: "FavoriteTagNames")
        let parsedSystem = FinderTags.systemTags(finderDefaults: fixture.defaults, syncedPreferencesURL: nil)
        #expect(parsedSystem.map(\.tag) == [
            FileTag(name: "紅色", color: .red),
            FileTag(name: "橙色", color: .orange),
            FileTag(name: "黃色", color: .yellow),
            FileTag(name: "綠色", color: .green),
            FileTag(name: "藍色", color: .blue),
            FileTag(name: "紫色", color: .purple),
            FileTag(name: "灰色", color: .gray)
        ])

        let settings = NotchSettings(defaults: fixture.defaults)
        let sidebar = SidebarLocations(defaults: fixture.defaults)
        #expect(sidebar.showsTags)
        let custom = try sidebar.upsertTag(named: "緊急專案", color: .purple)
        #expect(sidebar.visibleTagItems.contains(custom))
        sidebar.setTagVisible(false, for: "緊急專案")
        #expect(!sidebar.visibleTagItems.contains(custom))
        sidebar.setTagVisible(true, for: "緊急專案")
        #expect(sidebar.visibleTagItems.contains(custom))

        let targetFile = fixture.directory.appending(path: "Spec.md")
        let otherFile = fixture.directory.appending(path: "Readme.txt")
        try Data("spec".utf8).write(to: targetFile)
        try Data("readme".utf8).write(to: otherFile)

        let browser = FileBrowser(initialDirectory: fixture.directory, sidebar: sidebar, settings: settings)
        let accepted = browser.acceptFileDrop(into: .tag("緊急專案"), copies: false) { $0([targetFile]) }
        #expect(accepted)
        try await waitUntil { !browser.isUpdatingFiles && !browser.isLoading }

        let readTags = FinderTags.readFileTags(at: targetFile)
        #expect(readTags == [FileTag(name: "緊急專案", color: .purple)])
        let loadedEntry = try #require(browser.entries.first { $0.name == "Spec.md" })
        #expect(loadedEntry.tags == [FileTag(name: "緊急專案", color: .purple)])

        browser.filter = "緊急"
        #expect(browser.displayedEntries.map(\.name) == ["Spec.md"])
        browser.filter = ""

        browser.replayFileOperation(.undo)
        try await waitUntil { !browser.isUpdatingFiles && !browser.isLoading }
        #expect(FinderTags.readFileTags(at: targetFile).isEmpty)
        browser.replayFileOperation(.redo)
        try await waitUntil { !browser.isUpdatingFiles && !browser.isLoading }
        #expect(FinderTags.readFileTags(at: targetFile) == [FileTag(name: "緊急專案", color: .purple)])

        let renamed = try sidebar.renameTag("緊急專案", to: "核心專案")
        #expect(renamed == FileTag(name: "核心專案", color: .purple))
        #expect(!sidebar.allTags.contains { $0.name == "緊急專案" })
        #expect(sidebar.allTags.contains(renamed))

        // Tagged folders change icon color natively and invalidate FileIconCache when tag color changes.
        let taggedFolder = try fixture.createFolder("ColoredFolder")
        browser.reload()
        try await waitUntil { browser.entries.contains { $0.name == "ColoredFolder" } }
        let untaggedEntry = try #require(browser.entries.first { $0.name == "ColoredFolder" })
        #expect(untaggedEntry.folderTagColor == nil)
        let untaggedRGB = try centerRGB(await FileIconCache.loadIcon(for: untaggedEntry, scale: 2))
        #expect(untaggedRGB.b > untaggedRGB.r)

        try FinderTags.writeFileTags([FileTag(name: "紅色", color: .red)], to: taggedFolder)
        browser.reload()
        try await waitUntil {
            browser.entries.first { $0.name == "ColoredFolder" }?.folderTagColor == .red
        }
        let redEntry = try #require(browser.entries.first { $0.name == "ColoredFolder" })
        #expect(FileIconCache.cacheKey(for: redEntry) != FileIconCache.cacheKey(for: untaggedEntry))
        let redRGB = try centerRGB(await FileIconCache.loadIcon(for: redEntry, scale: 2))
        #expect(redRGB.r > redRGB.b + 0.3)

        try FinderTags.writeFileTags([FileTag(name: "綠色", color: .green)], to: taggedFolder)
        browser.reload()
        try await waitUntil {
            browser.entries.first { $0.name == "ColoredFolder" }?.folderTagColor == .green
        }
        let greenEntry = try #require(browser.entries.first { $0.name == "ColoredFolder" })
        let greenRGB = try centerRGB(await FileIconCache.loadIcon(for: greenEntry, scale: 2))
        #expect(greenRGB.g > greenRGB.r + 0.3 && greenRGB.g > greenRGB.b + 0.2)
    }

    @Test func largeFoldersReadEveryKindOfTagInNameOrder() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let manager = FileManager.default
        // Enough files to be read in more than one group of batches.
        let names = (0..<4_200).map { String(format: "file %04d.txt", $0) }
        for name in names {
            #expect(manager.createFile(atPath: fixture.directory.appending(path: name).path, contents: nil))
        }
        func file(_ index: Int) -> URL { fixture.directory.appending(path: names[index]) }
        try FinderTags.writeFileTags([FileTag(name: "Work", color: .blue), FileTag(name: "Later", color: .none)],
                                     to: file(0))
        try FinderTags.writeFileTags([FileTag(name: "Work", color: .blue)], to: file(4_199))
        // The system reports a Finder label as a tag, even on a file with no tags of its own.
        try (file(300) as NSURL).setResourceValue(NSNumber(value: FinderTagColor.red.rawValue), forKey: .labelNumberKey)
        try manager.createSymbolicLink(at: fixture.directory.appending(path: "link.txt"), withDestinationURL: file(0))
        try FinderTags.writeFileTags([FileTag(name: "Folder", color: .green)], to: fixture.createFolder("Tagged folder"))

        let entries = try await FileBrowser.readContents(of: fixture.directory, includeHidden: false)

        let order = entries.map(\.url.lastPathComponent)
        #expect(order.count == names.count + 2)
        #expect(order.first == "Tagged folder" && order.last == "link.txt"
            && order.dropFirst().dropLast().elementsEqual(names))
        var read: [String: [String]] = [:]
        var system: [String: [String]] = [:]
        for entry in entries {
            let name = entry.url.lastPathComponent
            if !entry.tags.isEmpty { read[name] = entry.tags.map(\.name) }
            let tagNames = try? URL(fileURLWithPath: entry.url.path).resourceValues(forKeys: [.tagNamesKey]).tagNames
            if let tagNames, !tagNames.isEmpty { system[name] = tagNames }
        }
        #expect(read == system)
        #expect(read.keys.sorted() == ["Tagged folder", "file 0000.txt", "file 0300.txt", "file 4199.txt", "link.txt"])
        #expect(read["link.txt"] == ["Work", "Later"])
        #expect(entries.first { $0.url.lastPathComponent == names[0] }?.tags
            == [FileTag(name: "Work", color: .blue), FileTag(name: "Later", color: .none)])
    }

    @Test func mediaFilesGeneratePreviewThumbnailsAndFallbackGracefully() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }

        func writeSolidPNG(color: NSColor, to url: URL) throws {
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            color.setFill()
            NSRect(x: 0, y: 0, width: 64, height: 64).fill()
            NSGraphicsContext.restoreGraphicsState()
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: url, options: .atomic)
        }

        func writeSolidVideo(red: UInt8, green: UInt8, blue: UInt8, to url: URL) async throws {
            let writer = try AVAssetWriter(url: url, fileType: .mov)
            let outputSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.jpeg,
                AVVideoWidthKey: 64,
                AVVideoHeightKey: 64
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
            input.expectsMediaDataInRealTime = false
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: attributes
            )
            writer.add(input)
            try #require(writer.startWriting())
            writer.startSession(atSourceTime: .zero)

            var optionalBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA,
                attributes as CFDictionary, &optionalBuffer
            )
            try #require(status == kCVReturnSuccess)
            let pixelBuffer = try #require(optionalBuffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<64 {
                    let row = ptr.advanced(by: y * bytesPerRow)
                    for x in 0..<64 {
                        let offset = x * 4
                        row[offset] = blue
                        row[offset + 1] = green
                        row[offset + 2] = red
                        row[offset + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            for frame in 0..<3 {
                let readyDeadline = ContinuousClock.now + .seconds(5)
                while !input.isReadyForMoreMediaData {
                    try #require(writer.status == .writing, "AVAssetWriter failed: \(String(describing: writer.error))")
                    try #require(ContinuousClock.now < readyDeadline, "Timed out waiting for AVAssetWriterInput readiness")
                    try await Task.sleep(for: .milliseconds(5))
                }
                let timestamp = CMTime(value: Int64(frame), timescale: 30)
                try #require(adaptor.append(pixelBuffer, withPresentationTime: timestamp))
            }
            input.markAsFinished()
            await writer.finishWriting()
            try #require(writer.status == .completed)
        }

        let greenURL = fixture.directory.appending(path: "GreenPhoto.png")
        let redVideoURL = fixture.directory.appending(path: "RedClip.mov")
        let brokenVideoURL = fixture.directory.appending(path: "Broken.mp4")
        let notesURL = fixture.directory.appending(path: "Notes.txt")
        _ = try fixture.createFolder("Fake.png")

        try writeSolidPNG(color: NSColor(deviceRed: 0, green: 0.92, blue: 0, alpha: 1), to: greenURL)
        try await writeSolidVideo(red: 235, green: 15, blue: 15, to: redVideoURL)
        try Data("not a valid video".utf8).write(to: brokenVideoURL)
        try Data("plain text".utf8).write(to: notesURL)

        let settings = NotchSettings(defaults: fixture.defaults)
        let browser = FileBrowser(initialDirectory: fixture.directory, settings: settings)
        browser.reload()
        try await waitUntil { browser.entries.count == 5 }

        let greenEntry = try #require(browser.entries.first { $0.name == "GreenPhoto.png" })
        let redVideoEntry = try #require(browser.entries.first { $0.name == "RedClip.mov" })
        let brokenVideoEntry = try #require(browser.entries.first { $0.name == "Broken.mp4" })
        let notesEntry = try #require(browser.entries.first { $0.name == "Notes.txt" })
        let fakeFolderEntry = try #require(browser.entries.first { $0.name == "Fake.png" })

        #expect(greenEntry.mediaThumbnailKind == .image)
        #expect(greenEntry.supportsMediaThumbnail)
        #expect(redVideoEntry.mediaThumbnailKind == .video)
        #expect(redVideoEntry.supportsMediaThumbnail)
        #expect(brokenVideoEntry.mediaThumbnailKind == .video)
        #expect(notesEntry.mediaThumbnailKind == nil)
        #expect(!notesEntry.supportsMediaThumbnail)
        #expect(fakeFolderEntry.mediaThumbnailKind == nil)
        #expect(!fakeFolderEntry.supportsMediaThumbnail)

        let greenThumb = await FileIconCache.loadIcon(for: greenEntry, scale: 2)
        let greenRGB = try centerRGB(greenThumb)
        #expect(greenRGB.g > greenRGB.r + 0.3 && greenRGB.g > greenRGB.b + 0.3)

        let greenURLThumb = await FileIconCache.loadIcon(forURL: greenURL, scale: 2)
        let greenURLRGB = try centerRGB(greenURLThumb)
        #expect(greenURLRGB.g > greenURLRGB.r + 0.3 && greenURLRGB.g > greenURLRGB.b + 0.3)

        // Modifying the image updates modificationDate -> cacheKey and returns the new thumbnail.
        let bumpedDate = Date(timeIntervalSinceNow: 15)
        try writeSolidPNG(color: NSColor(deviceRed: 0, green: 0.05, blue: 0.95, alpha: 1), to: greenURL)
        try FileManager.default.setAttributes([.modificationDate: bumpedDate], ofItemAtPath: greenURL.path)
        browser.reload()
        try await waitUntil {
            guard let updated = browser.entries.first(where: { $0.name == "GreenPhoto.png" }) else { return false }
            return updated.modified != greenEntry.modified
        }
        let blueEntry = try #require(browser.entries.first { $0.name == "GreenPhoto.png" })
        #expect(FileIconCache.cacheKey(for: blueEntry) != FileIconCache.cacheKey(for: greenEntry))
        let blueRGB = try centerRGB(await FileIconCache.loadIcon(for: blueEntry, scale: 2))
        #expect(blueRGB.b > blueRGB.g + 0.3 && blueRGB.b > blueRGB.r + 0.3)

        let redVideoThumb = await FileIconCache.loadIcon(for: redVideoEntry, scale: 2)
        let redVideoRGB = try centerRGB(redVideoThumb)
        #expect(redVideoRGB.r > redVideoRGB.b + 0.3 && redVideoRGB.r > redVideoRGB.g + 0.2)

        let brokenThumb = await FileIconCache.loadIcon(for: brokenVideoEntry, scale: 2)
        #expect(brokenThumb.size.width > 0 && brokenThumb.size.height > 0)
    }

    @Test func inspectedFileTagsKeepCapturedTargetsAndUndoPartialWritesAcrossTabs() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = ClipboardHistory(pasteboard: board, defaults: fixture.defaults,
                                         storageURL: fixture.directory.appending(path: "history.plist"))
        let tabs = BrowserTabs(initialDirectory: fixture.directory, settings: NotchSettings(defaults: fixture.defaults),
                               clipboardHistory: clipboard)
        let browser = tabs.active.browser
        let keep = fixture.directory.appending(path: "Keep.txt")
        let removed = fixture.directory.appending(path: "Removed.txt")
        for url in [keep, removed] { try Data().write(to: url) }
        tabs.setPanelVisible(true)
        defer { tabs.setPanelVisible(false) }
        try await waitUntil { browser.entries.count == 2 }
        browser.showInfo([fixture.directory.appending(path: "Missing.txt")])
        #expect(browser.inspectedItems == nil)
        browser.showInfo(Set(browser.entries.map(\.id)))
        let targets = try #require(browser.inspectedItems?.urls)
        try #require(Set(targets.map(\.lastPathComponent)) == ["Keep.txt", "Removed.txt"])
        try FileManager.default.removeItem(at: removed)
        try browser.createTag(named: "Work", color: .red, on: targets)
        try await waitUntil { !browser.isUpdatingFiles }
        #expect(browser.openError?.contains("Removed.txt") == true)
        #expect(FinderTags.readFileTags(at: keep).map(\.name) == ["Work"])
        browser.dismissInfo()
        tabs.add()
        let next = tabs.active.browser
        next.replayFileOperation(.undo)
        try await waitUntil { !next.isUpdatingFiles }
        #expect(FinderTags.readFileTags(at: keep).isEmpty)
        next.replayFileOperation(.redo)
        try await waitUntil { !next.isUpdatingFiles }
        #expect(FinderTags.readFileTags(at: keep).map(\.name) == ["Work"])

        next.showInfo()
        let directory = try #require(next.inspectedItems?.urls)
        #expect(directory == [next.directory])
        next.setTag(FileTag(name: "Folder", color: .blue), applied: true, on: directory)
        try await waitUntil { !next.isUpdatingFiles }
        #expect(try await FileBrowser.TagSelection.read(for: directory, catalog: next.sidebar.allTags).common == ["Folder"])
        next.clearTags(on: directory)
        try await waitUntil { !next.isUpdatingFiles }
        #expect(try await FileBrowser.TagSelection.read(for: directory, catalog: next.sidebar.allTags).applied.isEmpty)
        #expect(FinderTags.readFileTags(at: keep).map(\.name) == ["Work"])
    }

    @Test func sidebarTagEditsUpdateOtherTabsAndLeaveFailedSearchesRetryable() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = ClipboardHistory(pasteboard: board, defaults: fixture.defaults,
                                         storageURL: fixture.directory.appending(path: "history.plist"))
        let old = FileTag(name: "Before", color: .red)
        let new = FileTag(name: "After", color: .blue)
        let file = fixture.directory.appending(path: "Tagged.txt")
        try Data().write(to: file)
        try FinderTags.writeFileTags([old], to: file)
        let indexed = try await FileBrowser.readContents(of: fixture.directory, includeHidden: false)
        var searches: [String] = []
        let source = BrowserContentRefresh.Source(read: { target, hidden in
            if case .tag(let name) = target {
                searches.append(name)
                if searches.count == 1 { throw URLError(.timedOut) }
                return name == old.name ? indexed : []
            }
            return try await FileBrowser.readContents(at: target, includeHidden: hidden)
        }, searchUpdates: { _, _ in AsyncThrowingStream { $0.yield(indexed); $0.finish() } })
        let tabs = BrowserTabs(initialDirectory: fixture.directory, settings: NotchSettings(defaults: fixture.defaults),
                               clipboardHistory: clipboard, contentSource: source)
        tabs.setPanelVisible(true)
        defer { tabs.setPanelVisible(false) }
        let onTag = tabs.active
        try onTag.browser.sidebar.upsertTag(named: old.name, color: old.color)
        onTag.browser.showTag(old.name)
        tabs.add()
        let inHistory = tabs.active
        inHistory.browser.showTag(old.name)
        inHistory.browser.goBack()
        tabs.add()
        let origin = tabs.active.browser
        func rename() {
            origin.beginEditing(.renameTag(old.name))
            origin.editText = new.name
            origin.editTagColor = new.color
            origin.commitEditing()
        }
        rename()
        try await waitUntil { !origin.isUpdatingFiles }
        #expect(origin.openError != nil)
        #expect(origin.sidebar.allTags.contains(old))
        #expect(FinderTags.readFileTags(at: file) == [old])
        #expect(onTag.browser.destination == .tag(old.name))

        rename()
        try await waitUntil { !origin.isUpdatingFiles }
        #expect(origin.sidebar.allTags.contains(new))
        #expect(!origin.sidebar.allTags.contains(old))
        #expect(FinderTags.readFileTags(at: file) == [new])
        #expect(onTag.browser.destination == .tag(new.name))
        #expect(searches == [old.name, old.name])
        origin.replayFileOperation(.undo)
        try await waitUntil { !origin.isUpdatingFiles }
        #expect(origin.sidebar.allTags.contains(old) && !origin.sidebar.allTags.contains(new))
        #expect(FinderTags.readFileTags(at: file) == [old])
        #expect(onTag.browser.destination == .tag(old.name))
        origin.replayFileOperation(.redo)
        try await waitUntil { !origin.isUpdatingFiles }
        #expect(onTag.browser.destination == .tag(new.name))
        #expect(FinderTags.readFileTags(at: file) == [new])
        tabs.select(inHistory.id)
        tabs.goForward()
        #expect(inHistory.browser.destination == .tag(new.name))
        tabs.navigate(to: fixture.directory)
        try await waitUntil { inHistory.browser.entries.contains { $0.name == file.lastPathComponent } }
        inHistory.browser.deleteSidebarTag(new.name)
        try await waitUntil { !inHistory.browser.isUpdatingFiles }
        #expect(!origin.sidebar.allTags.contains(new))
        #expect(FinderTags.readFileTags(at: file).isEmpty)
        #expect(onTag.browser.destination == .folder(fixture.directory))
        #expect(!inHistory.browser.canGoBack)
        #expect(searches == [old.name, old.name, new.name])

        inHistory.browser.replayFileOperation(.undo)
        try await waitUntil { !inHistory.browser.isUpdatingFiles }
        #expect(origin.sidebar.allTags.contains(new))
        #expect(onTag.browser.destination == .tag(new.name))
        #expect(FinderTags.readFileTags(at: file) == [new])
        inHistory.browser.replayFileOperation(.redo)
        try await waitUntil { !inHistory.browser.isUpdatingFiles }
        #expect(!origin.sidebar.allTags.contains(new))
        #expect(onTag.browser.destination == .folder(fixture.directory))
        #expect(FinderTags.readFileTags(at: file).isEmpty)

        // Settings edits the sidebar catalog only. Its deletion still repairs every tab.
        try origin.sidebar.upsertTag(named: old.name, color: old.color)
        try FinderTags.writeFileTags([old], to: file)
        tabs.select(onTag.id)
        tabs.showTag(old.name)
        tabs.select(inHistory.id)
        tabs.showTag(old.name)
        tabs.goBack()
        origin.sidebar.deleteTag(old.name)
        #expect(onTag.browser.destination == .folder(fixture.directory))
        #expect(!inHistory.browser.canGoForward)
        #expect(FinderTags.readFileTags(at: file) == [old])
        #expect(searches == [old.name, old.name, new.name])
    }

    @Test func deleteConfirmationKeepsTheSelectedParentAndOriginalItem() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let manager = FileManager.default
        let trash = try fixture.createFolder("Trash")
        let folder = try fixture.createFolder("Trash/Folder")
        let top = trash.appending(path: "report.txt")
        let child = folder.appending(path: "report.txt")
        try Data([1]).write(to: top)
        try Data([2]).write(to: child)
        let browser = FileBrowser(initialDirectory: trash, sidebar: SidebarLocations(defaults: fixture.defaults, trashDirectory: trash),
                                  settings: NotchSettings(defaults: fixture.defaults))
        browser.reload()
        try await waitUntil { browser.entries.count == 2 }
        let entry = try #require(browser.entries.first(where: { $0.isFolder }))
        browser.toggleExpansion(of: entry, animateLayout: false)
        try await waitUntil { browser.expandedFolders[entry.url]?.count == 1 }
        let selected = try #require(browser.expandedFolders[entry.url]?.first?.id)
        var confirmed: [TrashRemovalRequest] = []
        browser.onConfirmDeletion = { _, _, requests in confirmed = requests }
        browser.requestDeleteImmediately([selected])
        try await waitUntil { confirmed.count == 1 }
        let saved = folder.appending(path: "saved.txt")
        try manager.moveItem(at: child, to: saved)
        try Data([3]).write(to: child)
        browser.deleteConfirmed(confirmed)
        try await waitUntil { !browser.isUpdatingFiles }
        #expect(browser.openError != nil)
        #expect(try Data(contentsOf: child) == Data([3]))
        #expect(try Data(contentsOf: top) == Data([1]))
        browser.onConfirmDeletion = { origin, _, requests in origin.deleteConfirmed(requests) }
        browser.requestDeleteImmediately([selected])
        try await waitUntil { !manager.fileExists(atPath: child.path) && !browser.isUpdatingFiles }
        #expect(!manager.fileExists(atPath: child.path))
        #expect(try Data(contentsOf: saved) == Data([2]))
        #expect(try Data(contentsOf: top) == Data([1]))

        let snapshot = try LocalFileOperations.deletionRequest(at: trash)
        let later = trash.appending(path: "Later.txt")
        try Data([4]).write(to: later)
        try LocalFileOperations.deleteConfirmed([snapshot], trashDirectory: trash) { _ in
            Issue.record("Unexpected authorization")
        }
        #expect(try manager.contentsOfDirectory(atPath: trash.path) == ["Later.txt"])
    }

    @Test func trashRetainsLiveOriginsBeyondFiveHundredAndChecksCurrentFileIdentity() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let parent = try fixture.createFolder("Trash")
        let location = FileTrash.isolated(parent)
        var moved: [URL] = []
        for i in 0..<501 {
            let url = fixture.directory.appending(path: "File-\(i)")
            try Data().write(to: url)
            moved.append(try location.move(url))
        }
        let sidebar = SidebarLocations(defaults: fixture.defaults, trashDirectory: parent)
        let browser = FileBrowser(initialDirectory: parent, sidebar: sidebar, settings: NotchSettings(defaults: fixture.defaults))
        browser.reload()
        try await waitUntil { browser.entries.count == 501 }
        #expect(browser.canPutBack(Set(browser.entries.map(\.id)), location: location))
        let index = location.originIndex()
        #expect(moved.allSatisfy { index.originalURL(for: $0)?.lastPathComponent == $0.lastPathComponent })
        let first = moved[0]
        try FileManager.default.moveItem(at: first, to: fixture.directory.appending(path: "elsewhere"))
        try Data().write(to: first)
        #expect(index.originalURL(for: first) == nil)
        #expect(!browser.canPutBack(Set(browser.entries.map(\.id)), location: location))
        try Data([7]).write(to: fixture.directory.appending(path: "File-2"))
        do {
            _ = try LocalFileOperations.putBack([moved[1], moved[2], moved[500]], from: parent, location: location)
            Issue.record("Put Back should report the occupied destination")
        } catch let error as LocalFileOperations.Failure {
            #expect(error.reversals.count == 2)
        }
        #expect(location.originalURL(for: moved[2])?.lastPathComponent == "File-2")
        #expect(try Data(contentsOf: fixture.directory.appending(path: "File-2")) == Data([7]))
        for name in ["File-1", "File-500"] {
            #expect(FileManager.default.fileExists(atPath: fixture.directory.appending(path: name).path))
        }
    }

    @Test func partialPutBackPreservesTheBlockedOriginAcrossUndoAndRedo() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let directory = try fixture.createFolder("Trash")
        let trash = FileTrash.isolated(directory)
        let restored = fixture.directory.appending(path: "restored")
        let blocked = fixture.directory.appending(path: "blocked")
        try Data([1]).write(to: restored)
        try Data([2]).write(to: blocked)
        let first = try trash.move(restored)
        let second = try trash.move(blocked)
        try Data([3]).write(to: blocked)
        let history = FileOperationHistory()
        let error = await history.perform {
            try LocalFileOperations.putBack([first, second], from: directory, location: trash)
        }
        #expect(error?.contains("blocked") == true)
        #expect(try Data(contentsOf: restored) == Data([1]))
        #expect(await history.replay(.undo) == nil)
        #expect(trash.originalURL(for: first)?.lastPathComponent == "restored")
        #expect(await history.replay(.redo) == nil)
        let reopened = FileTrash.isolated(directory)
        #expect(try Data(contentsOf: restored) == Data([1]))
        #expect(try Data(contentsOf: blocked) == Data([3]))
        #expect(try Data(contentsOf: second) == Data([2]))
        #expect(reopened.originalURL(for: second)?.path == blocked.resolvingSymlinksInPath().path)
        try FileManager.default.removeItem(at: blocked)
        _ = try LocalFileOperations.putBack([second], from: directory, location: reopened)
        #expect(try Data(contentsOf: blocked) == Data([2]))
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appending(path: ".notchfinder-trash-origins.plist").path))
    }

    @Test func originCleanupChecksIdentityAndLeavesOtherTrashDirectoriesAlone() throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let trash = FileTrash.isolated(try fixture.createFolder("Trash"))
        let other = FileTrash.isolated(try fixture.createFolder("Other Trash"))
        let sameName = fixture.directory.appending(path: "same-name")
        let elsewhere = fixture.directory.appending(path: "other-volume-item")
        for url in [sameName, elsewhere] { try Data().write(to: url) }
        let stale = try trash.move(sameName)
        let otherItem = try other.move(elsewhere)
        let staleKey = try #require(FileTrash.originKeys(for: stale)?.entry)
        try FileManager.default.moveItem(at: stale, to: fixture.directory.appending(path: "moved-elsewhere"))
        try Data().write(to: stale)

        let url = fixture.directory.appending(path: ".notchfinder-trash-origins.plist")
        var paths = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
        // Two current records and 497 legacy records put the next insertion at the cleanup boundary.
        for i in 0..<497 { paths["legacy-\(i)"] = "/saved/\(i)" }
        try PropertyListEncoder().encode(paths).write(to: url)
        let newest = fixture.directory.appending(path: "newest")
        try Data().write(to: newest)
        let last = try trash.move(newest)
        let after = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
        #expect(after[staleKey] == nil)
        #expect(after["legacy-0"] == "/saved/0")
        #expect(other.originalURL(for: otherItem)?.lastPathComponent == "other-volume-item")
        #expect(trash.originalURL(for: last)?.lastPathComponent == "newest")
    }

    @Test func putBackDistinguishesHardLinksAndSupportsLegacyOrigins() throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let manager = FileManager.default
        let trash = FileTrash.isolated(try fixture.createFolder("Trash"))
        let first = fixture.directory.appending(path: "a.txt")
        let second = fixture.directory.appending(path: "b.txt")
        try Data([9]).write(to: first)
        try manager.linkItem(at: first, to: second)
        let a = try trash.move(first)
        let b = try trash.move(second)
        #expect(trash.originalURL(for: a)?.path == first.resolvingSymlinksInPath().path)
        #expect(trash.originalURL(for: b)?.path == second.resolvingSymlinksInPath().path)
        let parent = try #require(trash.directory)
        _ = try LocalFileOperations.putBack([a, b], from: parent, location: trash)
        #expect(try Data(contentsOf: first) == Data([9]))
        #expect(try Data(contentsOf: second) == Data([9]))

        let legacySource = fixture.directory.appending(path: "legacy.txt")
        try Data().write(to: legacySource)
        let trashed = try trash.move(legacySource)
        let legacyKey = try #require(FileTrash.originKeys(for: trashed)?.legacy)
        let legacy = [legacyKey: legacySource.path]
        try PropertyListEncoder().encode(legacy).write(to: fixture.directory.appending(path: ".notchfinder-trash-origins.plist"))
        #expect(trash.originalURL(for: trashed)?.path == legacySource.path)
        let current = try trash.move(first)
        // Older releases decode the whole index as a string dictionary.
        let oldReader = try PropertyListDecoder().decode([String: String].self, from:
            Data(contentsOf: fixture.directory.appending(path: ".notchfinder-trash-origins.plist")))
        #expect(oldReader[legacyKey] == legacySource.path)
        let currentKey = try #require(FileTrash.originKeys(for: current)?.entry)
        #expect(oldReader[currentKey] == first.resolvingSymlinksInPath().path)
        #expect(trash.originalURL(for: trashed)?.path == legacySource.path)
        _ = try LocalFileOperations.putBack([trashed, current], from: parent, location: trash)
        #expect(manager.fileExists(atPath: legacySource.path))
    }

    @Test func fileInfoCountsOverlappingSelectionsOnceAndReportsUnreadableContents() throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let parent = try fixture.createFolder("Parent")
        let child = parent.appending(path: "Child.txt")
        try Data(repeating: 42, count: 60).write(to: child)
        let size = FileInfoView.computeTotalSize(of: [child, parent, child])
        #expect(size.isComplete && size.bytes == 60 && size.itemCount == 2)
        let restricted = try fixture.createFolder("Parent/Private")
        try Data([0]).write(to: restricted.appending(path: "hidden.txt"))
        try #require(chmod(restricted.path, 0) == 0)
        defer { _ = chmod(restricted.path, 0o700) }
        let partial = FileInfoView.computeTotalSize(of: [parent])
        #expect(!partial.isComplete && partial.bytes == 60)
    }

    @Test func lastLocationRestoresVirtualLocationsAndLegacyFolder() throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let defaults = fixture.defaults
        let settings = NotchSettings(defaults: defaults)
        settings.startupFolder = .last
        defaults.set(fixture.directory.path, forKey: "lastVisitedFolder")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let history = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: fixture.directory.appending(path: "history"))
        func launch() -> BrowserTabs {
            NotchController(settings: NotchSettings(defaults: defaults), shortcuts: PanelShortcuts(defaults: defaults),
                            clipboardHistory: history).tabs
        }
        let tabs = launch()
        #expect(tabs.active.browser.directory.path == fixture.directory.path)
        tabs.showRecentItems()
        #expect(launch().active.browser.showsRecentItems)
        tabs.showTag("Group:1")
        #expect(launch().active.browser.destination == .tag("Group:1"))
        tabs.showClipboard()
        #expect(settings.opensClipboardAtStartup && settings.startSearch == .tag("Group:1"))
        tabs.navigate(to: fixture.directory)
        #expect(settings.startSearch == nil && !settings.opensClipboardAtStartup)
    }

    @Test func quitWaitsForAnOrdinaryFileOperation() async throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let browser = FileBrowser(initialDirectory: fixture.directory, settings: NotchSettings(defaults: fixture.defaults))
        let history = browser.fileHistory
        let execute = try #require(history.reserve(from: browser))
        var replied = false
        let deferred = history.deferQuitIfRunning {
            #expect(!history.isRunning)
            replied = true
        }
        #expect(deferred)
        #expect(!replied && history.trashProgress == nil)
        execute { .files(nil) }
        try await waitUntil { replied }
        #expect(!history.deferQuitIfRunning { Issue.record("Unexpected reply") })
    }

    @Test func tabStripShowsDividersOnlyBetweenAdjacentInactiveTabs() throws {
        let fixture = try FeatureTestWorkspace()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let settings = NotchSettings(defaults: fixture.defaults)
        let clipboard = ClipboardHistory(pasteboard: board, defaults: fixture.defaults,
                                         storageURL: fixture.directory.appending(path: "history.plist"))
        let tabs = BrowserTabs(initialDirectory: fixture.directory, settings: settings, clipboardHistory: clipboard)
        tabs.add()
        tabs.add()
        let items = tabs.items
        #expect(items.count == 3)

        // [inactive, inactive, active] -> divider after 0 only
        tabs.select(items[2].id)
        #expect(BrowserTabStrip.showsDivider(after: 0, in: items, activeID: tabs.active.id))
        #expect(!BrowserTabStrip.showsDivider(after: 1, in: items, activeID: tabs.active.id))
        #expect(!BrowserTabStrip.showsDivider(after: 2, in: items, activeID: tabs.active.id))

        // [inactive, active, inactive] -> no dividers
        tabs.select(items[1].id)
        #expect(!BrowserTabStrip.showsDivider(after: 0, in: items, activeID: tabs.active.id))
        #expect(!BrowserTabStrip.showsDivider(after: 1, in: items, activeID: tabs.active.id))

        // [active, inactive, inactive] -> divider after 1 only
        tabs.select(items[0].id)
        #expect(!BrowserTabStrip.showsDivider(after: 0, in: items, activeID: tabs.active.id))
        #expect(BrowserTabStrip.showsDivider(after: 1, in: items, activeID: tabs.active.id))
        #expect(!BrowserTabStrip.showsDivider(after: 2, in: items, activeID: tabs.active.id))
    }

    private func centerRGB(_ image: NSImage) throws -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let bmp = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bmp)
        image.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
        NSGraphicsContext.restoreGraphicsState()
        let color = try #require(bmp.colorAt(x: 32, y: 32))
        return (color.redComponent, color.greenComponent, color.blueComponent)
    }

    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition(), sourceLocation: sourceLocation)
    }
}

private struct FeatureTestWorkspace {
    let directory: URL
    let defaults: UserDefaults
    private let identifier = "local.notchfinder.tests." + UUID().uuidString

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: identifier, directoryHint: .isDirectory)
        defaults = try #require(UserDefaults(suiteName: identifier))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func createFolder(_ name: String) throws -> URL {
        let folder = directory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: identifier)
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Stands in for Spotlight, whose index lags behind changes on disk.
private actor SearchIndex {
    private var files: [URL]?

    init(_ files: [URL]) { self.files = files }

    func update(_ files: [URL]?) { self.files = files }

    func search() throws -> [FileEntry] {
        guard let files else { throw URLError(.timedOut) }
        return files.map { FileBrowser.readEntry(at: $0) }
    }
}
