import AppKit
import Foundation
import SwiftUI
import Testing
@testable import NotchFinder

extension AppKitTests.FileShelfTests {
    @Test func collectsFilesFromSeveralFoldersOnceAndRestoresThemAfterRelaunch() async throws {
        let fixture = try ShelfFixture()
        defer { fixture.cleanUp() }
        let first = try fixture.file("A/First.txt")
        let second = try fixture.file("B/Second.txt")
        let trashed = try fixture.file("Trash/Old.txt")
        let shelf = fixture.shelf()
        #expect(!shelf.isVisible && !shelf.canAdd([]))

        await shelf.add([first, first])?.value
        await shelf.add([second, first])?.value
        #expect(shelf.items.map(\.entry.name) == ["First.txt", "Second.txt"])
        #expect(shelf.isVisible && shelf.hasMultipleAvailableItems)
        #expect(!shelf.canAdd([first, second]) && !shelf.canAdd([trashed]))
        #expect(shelf.add([trashed]) == nil)
        #expect(FileManager.default.fileExists(atPath: first.path))

        let restored = fixture.shelf()
        #expect(restored.isVisible && restored.items.map(\.url.path) == [first.path, second.path])
        restored.removeAll()
        #expect(restored.items.isEmpty && restored.isVisible)
        restored.panelDidHide()
        #expect(!restored.isVisible)
        #expect(fixture.shelf().items.isEmpty)
    }

    @Test func followsMovedFilesAndKeepsMissingOnesOutOfDrags() async throws {
        let fixture = try ShelfFixture()
        defer { fixture.cleanUp() }
        let moving = try fixture.file("A/Moving.txt")
        let deleted = try fixture.file("A/Deleted.txt")
        let trashed = try fixture.file("A/Trashed.txt")
        let shelf = fixture.shelf()
        await shelf.add([moving, deleted, trashed])?.value

        let moved = fixture.root.appending(path: "B/Renamed.txt")
        let inTrash = fixture.root.appending(path: "Trash/Trashed.txt")
        try fixture.move(moving, to: moved)
        try fixture.move(trashed, to: inTrash)
        try FileManager.default.removeItem(at: deleted)
        shelf.refresh()
        try await waitUntil { shelf.items.map(\.isAvailable) == [true, false, false] }
        #expect(shelf.items[0].entry.name == "Renamed.txt")
        #expect(!shelf.hasMultipleAvailableItems)
        #expect(shelf.beginDrag(Set(shelf.items.map(\.id))).map(\.path) == [moved.path])
        shelf.endDrag(.copy, isUpdatingFiles: false)
        #expect(shelf.items.map(\.entry.name) == ["Deleted.txt", "Trashed.txt"])

        // Undoing the move to the Trash makes the item available again.
        try fixture.move(inTrash, to: trashed)
        shelf.refresh()
        try await waitUntil { shelf.items.map(\.isAvailable) == [false, true] }
    }

    @Test func followsTheCollectedFileWhenAnotherOneTakesItsPath() async throws {
        let fixture = try ShelfFixture()
        defer { fixture.cleanUp() }
        let original = try fixture.file("A/Report.txt")
        await fixture.shelf().add([original])?.value
        let moved = fixture.root.appending(path: "B/Report.txt")
        try fixture.move(original, to: moved)
        try Data("someone else's".utf8).write(to: original)

        // The identity survives a relaunch.
        let shelf = fixture.shelf()
        #expect(shelf.beginDrag(Set(shelf.items.map(\.id))).map(\.path) == [moved.path])
        shelf.endDrag([], isUpdatingFiles: false)
        #expect(fixture.shelf().items.map(\.url.path) == [moved.path])
    }

    @Test func savingADocumentKeepsItsPathOnTheShelf() async throws {
        let fixture = try ShelfFixture()
        defer { fixture.cleanUp() }
        let replaced = try fixture.file("A/Replaced.txt")
        let backedUp = try fixture.file("A/BackedUp.txt")
        let trashed = try fixture.file("A/Trashed.txt")
        let shelf = fixture.shelf()
        await shelf.add([replaced, backedUp, trashed])?.value

        try Data("version 2".utf8).write(to: replaced, options: .atomic)
        // Some editors rename the original to a backup, and others move it to the Trash.
        try fixture.move(backedUp, to: fixture.root.appending(path: "A/BackedUp.txt~"))
        try fixture.move(trashed, to: fixture.trash.appending(path: "Trashed.txt"))
        for file in [backedUp, trashed] { try Data("version 2".utf8).write(to: file) }

        let urls = shelf.beginDrag(Set(shelf.items.map(\.id)))
        #expect(urls.map(\.path) == [replaced, backedUp, trashed].map(\.path))
        #expect(try urls.allSatisfy { try Data(contentsOf: $0) == Data("version 2".utf8) })
        shelf.endDrag([], isUpdatingFiles: false)

        // The new version is the one to follow from now on.
        let moved = fixture.root.appending(path: "B/Replaced.txt")
        try fixture.move(replaced, to: moved)
        try Data("unrelated".utf8).write(to: replaced)
        #expect(shelf.beginDrag([shelf.items[0].id]).map(\.path) == [moved.path])
    }

    @Test func missingShelfItemsOfferOnlyRemovalToVoiceOver() async throws {
        let fixture = try ShelfFixture()
        defer { fixture.cleanUp() }
        let files = try ["A/Kept.txt", "A/Deleted.txt"].map(fixture.file)
        let settings = NotchSettings(defaults: fixture.defaults)
        let clipboard = ClipboardHistory(defaults: fixture.defaults, storageURL: fixture.root.appending(path: "clipboard.plist"))
        let tabs = BrowserTabs(initialDirectory: fixture.root, settings: settings, clipboardHistory: clipboard,
                               sidebar: SidebarLocations(defaults: fixture.defaults, trashDirectory: fixture.trash))
        await tabs.shelf.add(files)?.value
        try FileManager.default.removeItem(at: files[1])
        tabs.shelf.refresh()
        try await waitUntil { tabs.shelf.items.map(\.isAvailable) == [true, false] }

        let host = NSHostingView(rootView: ShelfStrip(shelf: tabs.shelf, tabs: tabs, settings: settings,
                                                       onFileDragMoved: { _ in }, onFileDragEnded: {}))
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 600, height: 120), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        // SwiftUI builds its accessibility tree only when an assistive app asks for it.
        func setAssistiveAccess(_ enabled: Bool) {
            NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                         with: enabled, with: "AXEnhancedUserInterface")
        }
        setAssistiveAccess(true)
        defer { setAssistiveAccess(false) }
        func actions(of label: String) -> Set<String>? {
            host.layoutSubtreeIfNeeded()
            func find(_ element: NSObject) -> Set<String>? {
                if element.value(forKey: "accessibilityLabel") as? String == label {
                    let actions = element.value(forKey: "accessibilityCustomActions") as? [NSAccessibilityCustomAction]
                    return Set((actions ?? []).map(\.name))
                }
                let children = element.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
                return children.lazy.compactMap(find).first
            }
            return find(host)
        }
        try await waitUntil { actions(of: "Kept.txt") != nil }
        #expect(actions(of: "Kept.txt") == [L10n.text("開啟"), L10n.text("從暫存架移除")])
        #expect(actions(of: L10n.text("找不到「%@」", "Deleted.txt")) == [L10n.text("從暫存架移除")])
    }

    @Test func itemsLeaveTheShelfOnlyAfterTheyAreDelivered() async throws {
        let fixture = try ShelfFixture()
        defer { fixture.cleanUp() }
        let files = try ["A/One.txt", "B/Two.txt", "C/Three.txt"].map(fixture.file)
        let shelf = fixture.shelf()
        await shelf.add(files)?.value
        let all = Set(shelf.items.map(\.id))

        // A cancelled drag and a link leave everything in place.
        for operation in [NSDragOperation(), .link] {
            #expect(shelf.beginDrag(all).count == 3)
            shelf.endDrag(operation, isUpdatingFiles: false)
            #expect(shelf.items.count == 3)
        }

        // A failed move inside the app keeps the files that stayed behind.
        _ = shelf.beginDrag(all)
        shelf.endDrag(.move, isUpdatingFiles: true)
        #expect(shelf.items.count == 3)
        try fixture.move(files[0], to: fixture.root.appending(path: "C/One.txt"))
        shelf.fileOperationDidFinish(message: "Two.txt already exists")
        #expect(shelf.items.map(\.entry.name) == ["Two.txt", "Three.txt"])

        // The operation can finish before AppKit reports the end of the drag.
        _ = shelf.beginDrag(all)
        shelf.fileOperationDidFinish(message: "Two.txt already exists")
        shelf.endDrag(.move, isUpdatingFiles: false)
        #expect(shelf.items.count == 2)

        _ = shelf.beginDrag(all)
        shelf.endDrag(.move, isUpdatingFiles: true)
        shelf.fileOperationDidFinish(message: nil)
        #expect(shelf.items.isEmpty)
    }

    @Test func movingShelfItemsIntoAFolderEmptiesTheShelfAndSupportsUndo() async throws {
        let fixture = try ShelfFixture()
        defer { fixture.cleanUp() }
        let files = try ["A/One.txt", "B/Two.txt"].map(fixture.file)
        let target = fixture.root.appending(path: "Target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let settings = NotchSettings(defaults: fixture.defaults)
        let clipboard = ClipboardHistory(defaults: fixture.defaults, storageURL: fixture.root.appending(path: "clipboard.plist"))
        let tabs = BrowserTabs(initialDirectory: fixture.root.appending(path: "A"), settings: settings, clipboardHistory: clipboard,
                               sidebar: SidebarLocations(defaults: fixture.defaults, trashDirectory: fixture.trash))
        let browser = tabs.active.browser
        tabs.setPanelVisible(true)
        defer { tabs.setPanelVisible(false) }
        try await waitUntil { browser.entries.count == 1 }

        browser.addToShelf(Set(browser.entries.map(\.id)))
        try await waitUntil { tabs.shelf.items.count == 1 }
        await tabs.shelf.add(files)?.value
        #expect(tabs.shelf.items.map(\.entry.name) == ["One.txt", "Two.txt"])

        let dragged = tabs.shelf.beginDrag(Set(tabs.shelf.items.map(\.id)))
        #expect(browser.acceptFileDrop(into: .folder(target), copies: false) { $0(dragged) })
        tabs.shelf.endDrag(.move, isUpdatingFiles: browser.isUpdatingFiles)
        try await waitUntil { !browser.isUpdatingFiles }
        #expect(tabs.shelf.items.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).sorted() == ["One.txt", "Two.txt"])
        browser.replayFileOperation(.undo)
        try await waitUntil { !browser.isUpdatingFiles }
        #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func shelfDragsOfferMovesAndLinksWithoutActingAsFolderItems() {
        let target = FileDragTarget()
        target.entry = FileEntry(unreadItemAt: URL(filePath: "/tmp/Note.txt"))
        #expect(target.browserEntryURL == target.entry?.url)
        target.isShelfItem = true
        #expect(target.browserEntryURL == nil)
        let allowed = target.draggingSession(NSDraggingSession(), sourceOperationMaskFor: .withinApplication)
        let folder = FileBrowser.DropDestination.folder(URL(filePath: "/tmp"))
        #expect(FileDropRegion.operation(for: folder, allowed: allowed, optionDown: false, sameVolume: true) == .move)
        #expect(FileDropRegion.operation(for: .tag("Red"), allowed: allowed, optionDown: false, sameVolume: true) == .link)
        // A shelf must never tell the source app that its file was moved or deleted.
        #expect(FileDropRegion.referenceOperation(allowed: [.move, .delete]).isEmpty)
    }

    @Test func droppingOnThePanelFillsTheShelfAndEachTileDragsItsOwnFiles() async throws {
        let fixture = try ShelfFixture()
        defer { fixture.cleanUp() }
        let files = try ["A/One.txt", "B/Two.txt"].map(fixture.file)
        let settings = NotchSettings(defaults: fixture.defaults)
        settings.animation = .off
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = ClipboardHistory(pasteboard: board, defaults: fixture.defaults,
                                         storageURL: fixture.root.appending(path: "clipboard.plist"))
        let tabs = BrowserTabs(initialDirectory: files[0].deletingLastPathComponent(), settings: settings, clipboardHistory: clipboard,
                               sidebar: SidebarLocations(defaults: fixture.defaults, trashDirectory: fixture.trash))
        let panel = NotchPanel(rootView: BrowserPanel(
            tabs: tabs, settings: settings, quickLookSources: QuickLookSources(),
            close: {}, openSettings: {}, confirmEmptyTrash: {}, onFileSelectionChange: {},
            clipboardPaste: ClipboardPaste(history: clipboard, desktop: .live, folder: { nil }, dismissPanel: {}),
            resizeHandle: PanelResizeHandle(begin: {}, update: { _ in }, end: {}),
            onFileDragEnded: {}
        ))
        // The narrowest panel must still fit the shelf button.
        panel.setFrame(NSRect(x: 80, y: 80, width: 540, height: 360), display: false)
        panel.animatedContent.fitExpandedPanel()
        panel.orderFrontRegardless()
        tabs.setPanelVisible(true)
        defer {
            tabs.setPanelVisible(false)
            panel.orderOut(nil)
        }
        func views<T: NSView>(_ type: T.Type) -> [T] {
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            func scan(_ view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap(scan) }
            return panel.contentView.map(scan) ?? []
        }
        func shelfTiles() -> [FileDragTarget] { views(FileDragTarget.self).filter(\.isShelfItem) }

        // The top of the panel accepts files across its whole width, even before the shelf appears.
        try await waitUntil { views(ShelfDropRegion.Receiver.self).count == 2 }
        func top() -> [ShelfDropRegion.Receiver] {
            views(ShelfDropRegion.Receiver.self).sorted { $0.bounds.width < $1.bounds.width }
        }
        let (sidebar, header) = (top()[0], top()[1])
        #expect(sidebar.bounds.width + header.bounds.width > 500 && !tabs.shelf.isVisible)
        let toolbarHeight = header.bounds.height
        let first = TestDrag([files[0]], operations: [.copy, .move])
        defer { first.release() }
        #expect(sidebar.draggingEntered(first) == .copy && tabs.shelf.isDropTarget)
        #expect(header.draggingEntered(first) == .copy)
        sidebar.draggingExited(first)
        #expect(tabs.shelf.isDropTarget)
        header.draggingExited(first)
        #expect(!tabs.shelf.isDropTarget)
        #expect(sidebar.performDragOperation(first))
        try await waitUntil { shelfTiles().count == 1 && header.bounds.height > toolbarHeight + 40 }
        #expect(header.draggingEntered(first).isEmpty && !tabs.shelf.isDropTarget)

        let second = TestDrag([files[1]], operations: [.copy, .link])
        defer { second.release() }
        #expect(header.draggingEntered(second) == .link && header.performDragOperation(second))
        try await waitUntil { shelfTiles().count == 3 }

        var dragged: Set<[String]> = []
        for tile in shelfTiles() {
            let center = tile.convert(NSPoint(x: tile.bounds.midX, y: tile.bounds.midY), to: nil)
            #expect(panel.table(at: center) == nil && panel.fileDragSource(at: center, in: nil) === tile)
            dragged.insert(tile.files().map(\.lastPathComponent))
        }
        #expect(dragged == [["One.txt"], ["Two.txt"], ["One.txt", "Two.txt"]])
        let stack = try #require(shelfTiles().first { $0.files().count == 2 })
        stack.didDrag(.copy)
        #expect(tabs.shelf.items.isEmpty && files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func notchAcceptsFilesAndThePanelRetractsWhenTheyAreDraggedOut() async throws {
        guard let screen = NSScreen.screens.first else { return }
        let fixture = try ShelfFixture()
        defer { fixture.cleanUp() }
        let settings = NotchSettings(defaults: fixture.defaults)
        settings.hoverDelay = 0
        settings.animation = .off
        let trigger = NotchGeometry.trigger(frame: screen.frame, visibleFrame: screen.visibleFrame, notch: NotchGeometry(screen: screen))
        let pointer = NSPoint(x: trigger.midX, y: trigger.midY)
        var draggingFiles = false
        let clipboard = ClipboardHistory(defaults: fixture.defaults, storageURL: fixture.root.appending(path: "clipboard.plist"))
        let app = NSApplication.shared
        let previousAppearance = app.appearance
        defer { app.appearance = previousAppearance }
        let controller = NotchController(settings: settings, shortcuts: PanelShortcuts(defaults: fixture.defaults),
                                         clipboardHistory: clipboard, focusDesktop: PanelFocusDesktop(
            isCurrentAppActive: { true }, frontmostApplication: { nil }, activateCurrentApp: {},
            isMouseButtonDown: { draggingFiles }, isWindowTopmost: { panel, point in panel.frame.contains(point) },
            dragPasteboardHasFiles: { _ in draggingFiles }
        ))
        controller.start()
        controller.stop()
        defer { controller.hidePanel() }

        controller.updateHover(at: pointer)
        #expect(controller.isPanelVisible && !controller.tabs.shelf.isVisible)
        controller.hidePanel()
        controller.updateHover(at: NSPoint(x: screen.frame.midX, y: screen.frame.minY))

        draggingFiles = true
        controller.updateHover(at: pointer)
        #expect(controller.isPanelVisible && controller.tabs.shelf.isVisible)

        // The panel opens below the notch, so a separate window accepts files dropped on the notch itself.
        func notchWindow() -> NotchDropWindow? {
            app.windows.compactMap { $0 as? NotchDropWindow }.first { $0.isVisible && $0.frame == trigger }
        }
        let window = try #require(notchWindow())
        let receiver = try #require(window.contentView as? ShelfDropRegion.Receiver)
        let drag = TestDrag([try fixture.file("A/One.txt")], operations: .copy)
        defer { drag.release() }
        draggingFiles = false
        controller.updateHover(at: pointer)
        #expect(window.isVisible)
        #expect(receiver.draggingEntered(drag) == .copy && receiver.performDragOperation(drag))
        try await waitUntil { controller.tabs.shelf.items.count == 1 }
        window.mouseIsUp(now: ProcessInfo.processInfo.systemUptime + 1)
        #expect(!window.isVisible)

        // Dragging out of the shelf uncovers the windows behind the panel, unless the user keeps it open.
        let outside = NSPoint(x: screen.frame.midX, y: screen.frame.minY)
        controller.shelfDragMoved(to: pointer)
        #expect(controller.isPanelVisible)
        settings.panelPinned = true
        controller.shelfDragMoved(to: outside)
        #expect(controller.isPanelVisible)
        settings.panelPinned = false
        controller.shelfDragMoved(to: outside)
        #expect(!controller.isPanelVisible && controller.tabs.shelf.items.count == 1 && controller.tabs.shelf.isVisible)
        controller.tabs.shelf.removeAll()
        controller.tabs.shelf.panelDidHide()
        #expect(!controller.tabs.shelf.isVisible)
    }

    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition(), sourceLocation: sourceLocation)
    }
}

@MainActor
private struct ShelfFixture {
    let root: URL
    let trash: URL
    let defaults: UserDefaults
    private let identifier = "local.notchfinder.tests." + UUID().uuidString

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: identifier, directoryHint: .isDirectory).standardizedFileURL
        trash = root.appending(path: "Trash", directoryHint: .isDirectory)
        defaults = try #require(UserDefaults(suiteName: identifier))
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    }

    func shelf() -> FileShelf { FileShelf(defaults: defaults, trashDirectory: trash) }

    func file(_ path: String) throws -> URL {
        let url = root.appending(path: path, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(path.utf8).write(to: url)
        return url
    }

    func move(_ source: URL, to target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: source, to: target)
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: identifier)
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class TestDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingSourceOperationMask: NSDragOperation
    let draggingDestinationWindow: NSWindow? = nil
    let draggingLocation = NSPoint.zero
    let draggedImageLocation = NSPoint.zero
    let draggedImage: NSImage? = nil
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight = NSSpringLoadingHighlight.none

    init(_ urls: [URL], operations: NSDragOperation) {
        draggingSourceOperationMask = operations
        super.init()
        draggingPasteboard.writeObjects(urls.map { $0 as NSURL })
    }

    func release() { draggingPasteboard.releaseGlobally() }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
