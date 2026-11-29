import AppKit

@MainActor
struct PanelDoubleClickTracker {
    static let dragThreshold: CGFloat = 4
    static let releaseSlop: CGFloat = 6
    static let duplicateActionSuppressionInterval: TimeInterval = 0.08

    @MainActor
    private struct Pending {
        let url: URL
        let destination: FileBrowser.Destination
        let generation: UInt64
        let origin: NSPoint
        let timestamp: TimeInterval
        var secondPressOrigin: NSPoint?

        func matches(entryURL: URL?, at point: NSPoint, in browser: FileBrowser) -> (matched: Bool, scrolledColumn: Bool) {
            if entryURL == url { return (true, false) }
            // Selecting a folder in Columns view reveals a deeper column and scrolls horizontally before Click 2 lands.
            let scrolledColumn = browser.displayMode == .columns
                && browser.columnPath.last == url
                && hypot(point.x - origin.x, point.y - origin.y) <= PanelDoubleClickTracker.dragThreshold
            return (scrolledColumn, scrolledColumn)
        }
    }

    private var recentlyClosedFolder: (url: URL, time: TimeInterval)?
    private var reselectedFolderAfterPreview: URL?
    private var pending: Pending?
    private var lastFallbackOpen: (items: Set<URL>, time: TimeInterval)?

    mutating func reset() {
        pending = nil
    }

    mutating func didDismissFolderPreview(_ url: URL, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        recentlyClosedFolder = (url, now)
    }

    mutating func registerMouseDown(clickCount: Int, point: NSPoint, timestamp: TimeInterval,
                                    unmodified: Bool, onDisclosure: Bool, showsClipboard: Bool,
                                    entryURL: URL?, browser: FileBrowser,
                                    doubleClickInterval: TimeInterval = NSEvent.doubleClickInterval) {
        // End the table's double-click sequence when the user dismisses a folder preview.
        reselectedFolderAfterPreview = recentlyClosedFolder.flatMap {
            timestamp - $0.time <= doubleClickInterval ? $0.url : nil
        }
        recentlyClosedFolder = nil

        guard unmodified, !onDisclosure, !showsClipboard else {
            pending = nil
            return
        }
        if clickCount == 1 {
            guard let entryURL, reselectedFolderAfterPreview != entryURL else {
                pending = nil
                return
            }
            pending = Pending(
                url: entryURL,
                destination: browser.destination,
                generation: browser.openGeneration,
                origin: point,
                timestamp: timestamp
            )
            return
        }
        if clickCount == 2, var current = pending,
           browser.destination == current.destination,
           timestamp - current.timestamp <= doubleClickInterval,
           reselectedFolderAfterPreview != current.url,
           current.matches(entryURL: entryURL, at: point, in: browser).matched {
            current.secondPressOrigin = point
            pending = current
            return
        }
        pending = nil
    }

    mutating func completeIfNeeded(at point: NSPoint, timestamp: TimeInterval,
                                   showsClipboard: Bool, isEditingText: Bool,
                                   entryURL: URL?, browser: FileBrowser,
                                   now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                                   doubleClickInterval: TimeInterval = NSEvent.doubleClickInterval) {
        guard let current = pending else { return }
        pending = nil
        guard let pressOrigin = current.secondPressOrigin,
              hypot(point.x - pressOrigin.x, point.y - pressOrigin.y) < Self.releaseSlop,
              !showsClipboard, !isEditingText,
              browser.destination == current.destination,
              browser.openGeneration == current.generation,
              timestamp - current.timestamp <= doubleClickInterval * 1.5 else { return }
        let match = current.matches(entryURL: entryURL, at: point, in: browser)
        guard match.matched else { return }
        if !browser.selection.contains(current.url) {
            if browser.displayMode == .columns {
                let parentColumn = browser.columnPath.dropLast().last
                browser.selectColumnItems([current.url], in: match.scrolledColumn ? parentColumn : browser.activeColumn)
            } else {
                browser.selectItems([current.url])
            }
        }
        let items: Set<URL> = browser.selection.contains(current.url) ? browser.selection : [current.url]
        lastFallbackOpen = (items, now)
        browser.openItems(items)
    }

    func shouldIgnorePrimaryAction(for items: Set<URL>, event: NSEvent?,
                                   now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if let event, event.type == .leftMouseDown || event.type == .leftMouseUp {
            if !event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty {
                return true
            }
            if let folder = reselectedFolderAfterPreview, items == [folder] {
                return true
            }
        }
        if let lastFallbackOpen,
           now - lastFallbackOpen.time < Self.duplicateActionSuppressionInterval,
           lastFallbackOpen.items == items {
            return true
        }
        return false
    }
}
