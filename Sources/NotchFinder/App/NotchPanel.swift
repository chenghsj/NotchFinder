import AppKit
import QuickLookUI

@MainActor
final class NotchPanel: NSPanel, FilePreviewWindows, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    let animatedContent: AnimatedPanelView
    private let quickLookSources: QuickLookSources
    var onDismiss: (() -> Void)?
    struct MouseTrackingSource {
        var isButtonDown: @MainActor () -> Bool = { FileClickTracking.isButtonDown }
        var nextEvent: @MainActor (NSEvent.EventTypeMask, Date, Bool) -> NSEvent? = { mask, deadline, dequeue in
            NSApp.nextEvent(matching: mask, until: deadline, inMode: .eventTracking, dequeue: dequeue)
        }
    }

    private static weak var dispatchingPanel: NotchPanel?
    static var current: NotchPanel? {
        dispatchingPanel ?? (NSApp.currentEvent?.window as? NotchPanel)
    }

    var beforeActivating: (() -> Void)?
    var onExplicitFocus: (() -> Void)?
    var onMouseDown: (() -> Void)?
    var onFileListHeaderPress: (() -> Void)?
    var onNavigateHistory: ((_ forward: Bool) -> Bool)?
    var auxiliaryHistoryKeyAction: ((NSEvent) -> Bool)?
    var onEmptyTableClick: (() -> Bool)?
    var keyAction: ((NSEvent, Bool) -> Bool)?
    var previewKeyCommand: ((NSEvent) -> PanelCommand?)?
    var isWindowTopmost: (_ panel: NSWindow, _ point: NSPoint) -> Bool = { panel, point in
        panel.frame.contains(point)
            && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == panel.windowNumber
    }
    var isInsideTrigger: ((NSPoint) -> Bool)?
    var currentMouseLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var mouseTracking = MouseTrackingSource()
    private var dispatchingEvent: NSEvent?
    private var previewItems: [URL] = []
    private let tabs: BrowserTabs
    private let settings: NotchSettings
    private(set) lazy var preview = FilePreviewSession(windows: self)
    private var isOpeningNativePreviewWithoutItems = false
    private weak var previewWindow: QLPreviewPanel?
    private var folderPreviewWindow: FolderPreviewPanel?
    private var doubleClick = PanelDoubleClickTracker()
    private var historyEventMonitor: Any?
    private var globalHistoryMonitor: Any?
    private lazy var historySwipe = PanelHistorySwipe(host: self)
    private var previewEventMonitor: Any?
    private var forwardingPreviewClick = false
    private var nativeCloseButtonAction: (button: NSButton, target: AnyObject?, action: Selector?)?

    var canPresent: Bool { isVisible }
    var visibleFolder: URL? {
        guard let folderPreviewWindow, folderPreviewWindow.isVisible else { return nil }
        return folderPreviewWindow.folderURL
    }
    var folderIsClosing: Bool { folderPreviewWindow?.ignoresMouseEvents == true }
    var nativeState: FilePreviewSession.NativeState {
        guard let previewWindow else { return .closed }
        if previewWindow.ignoresMouseEvents { return .closing }
        return previewWindow.isVisible ? .open : .closed
    }

    init(rootView: BrowserPanel) {
        tabs = rootView.tabs
        settings = rootView.settings
        quickLookSources = rootView.quickLookSources
        animatedContent = AnimatedPanelView(rootView: rootView)
        super.init(
            contentRect: NSRect(origin: .zero, size: NotchGeometry.defaultPanelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        contentView = animatedContent
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    var isEditingText: Bool {
        (firstResponder as? NSTextView)?.isFieldEditor == true
    }

    weak var searchField: NSTextField?
    var searchEditor: NSTextView? { searchField?.currentEditor() as? NSTextView }

    func isTopWindow(at point: NSPoint) -> Bool {
        isWindowTopmost(self, point)
    }

    func focusForInteraction() {
        onExplicitFocus?()
        if NSWorkspace.shared.frontmostApplication != .current {
            beforeActivating?()
            NSApp.activate()
        }
        if !isKeyWindow { makeKey() }
    }

    override func orderOut(_ sender: Any?) {
        if let historyEventMonitor { NSEvent.removeMonitor(historyEventMonitor) }
        if let globalHistoryMonitor { NSEvent.removeMonitor(globalHistoryMonitor) }
        historyEventMonitor = nil
        globalHistoryMonitor = nil
        historySwipe.reset()
        doubleClick.reset()
        super.orderOut(sender)
    }

    // MARK: - History Navigation

    func startHistoryEventMonitor() {
        guard historyEventMonitor == nil else { return }
        // Mouse drivers may send navigation gestures to the foreground app while our panel is pinned.
        globalHistoryMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.otherMouseDown, .swipe]) { [weak self] event in
            guard let self, isVisible, !ignoresMouseEvents,
                  isPointerOverHistoryTarget(at: currentMouseLocation()), handleHistoryEvent(event) else { return }
            onMouseDown?()
        }
        // Handle history events before AppKit drops or misroutes them on an inactive or non-key panel.
        historyEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.otherMouseDown, .otherMouseUp, .swipe, .keyDown]
        ) { [weak self] event in
            guard let self else { return event }
            return self.filterLocalHistoryEvent(event, mouseLocation: self.currentMouseLocation())
        }
    }

    func filterLocalHistoryEvent(_ event: NSEvent, mouseLocation: NSPoint = NSEvent.mouseLocation,
                                 activeKeyWindow: NSWindow? = NSApp.keyWindow) -> NSEvent? {
        guard isVisible, !ignoresMouseEvents else { return event }
        if event.type == .keyDown {
            let targetWindow = event.window ?? activeKeyWindow
            guard targetWindow !== self,
                  (targetWindow?.firstResponder as? NSTextView)?.isFieldEditor != true,
                  attachedSheet == nil,
                  isPointerOverHistoryTarget(at: mouseLocation),
                  auxiliaryHistoryKeyAction?(event) == true else { return event }
            return nil
        }
        let point = historyEventScreenPoint(event, mouseLocation: mouseLocation)
        guard isPointerOverHistoryTarget(at: point) else { return event }
        if event.type == .otherMouseUp, (3...4).contains(event.buttonNumber) {
            return attachedSheet == nil ? nil : event
        }
        guard handleHistoryEvent(event) else { return event }
        if event.type == .otherMouseDown { onMouseDown?() }
        return nil
    }

    private func historyEventScreenPoint(_ event: NSEvent, mouseLocation: NSPoint) -> NSPoint {
        if event.type == .swipe { return mouseLocation }
        if let window = event.window { return window.convertPoint(toScreen: event.locationInWindow) }
        return event.cgEvent?.unflippedLocation ?? mouseLocation
    }

    func isPointerOverHistoryTarget(at point: NSPoint) -> Bool {
        if frame.contains(point) { return isTopWindow(at: point) }
        return isInsideTrigger?(point) == true
    }

    override func wantsScrollEventsForSwipeTracking(on axis: NSEvent.GestureAxis) -> Bool {
        axis == .horizontal && swipeNavigation != nil
    }

    override func scrollWheel(with event: NSEvent) {
        if !historySwipe.handleResponderEvent(event) { super.scrollWheel(with: event) }
    }

    private func handleHistoryEvent(_ event: NSEvent) -> Bool {
        let forward: Bool
        switch event.type {
        case .otherMouseDown where (3...4).contains(event.buttonNumber):
            forward = event.buttonNumber == 4
        case .swipe where event.deltaX != 0:
            forward = event.deltaX < 0
        default:
            return false
        }
        return attachedSheet == nil && onNavigateHistory?(forward) == true
    }

    // MARK: - Quick Look & Folder Preview

    func presentFolder(_ folder: FileEntry, followingSelection: Bool) {
        let sourceFrame: () -> NSRect = { [weak self, url = folder.url] in
            guard let self else { return .zero }
            return quickLookSources.screenFrame(for: url, in: self)
        }
        let hidden = tabs.active.browser.showsHidden
        if let window = folderPreviewWindow, !window.ignoresMouseEvents, window.isVisible || followingSelection {
            let resuming = !window.isVisible
            window.updateFolder(folder, includeHidden: hidden, interfaceSize: settings.interfaceSize,
                                sourceFrame: sourceFrame, reload: resuming)
            if resuming {
                window.show(above: self, animation: settings.animation, followingSelection: true, sourceFrame: sourceFrame)
            }
            return
        }

        folderPreviewWindow?.close()
        let window = FolderPreviewPanel(folder: folder, includeHidden: hidden, interfaceSize: settings.interfaceSize)
        window.commandForKey = previewKeyCommand
        window.onDismiss = { [weak self] url in
            self?.doubleClick.didDismissFolderPreview(url)
        }
        window.onClose = { [weak self, weak window] in
            guard let self, folderPreviewWindow === window else { return }
            folderPreviewWindow = nil
        }
        folderPreviewWindow = window
        focusForInteraction()
        window.show(above: self, animation: settings.animation, followingSelection: followingSelection, sourceFrame: sourceFrame)
    }

    func dismissFolder(_ disposition: FilePreviewSession.FolderDismissal) {
        guard let window = folderPreviewWindow else { return }
        switch disposition {
        case .keepForSelection: window.hideForSelectionChange()
        case .animated where window.isVisible: window.dismiss()
        default: window.close()
        }
    }

    func reopenFolder() { folderPreviewWindow?.toggleVisibility() }

    func togglePreview() {
        let browser = tabs.active.browser
        if !preview.toggle(for: browser.selection) { browser.showPreview(browser.selection) }
    }

    func dismissNative(followingSelection: Bool) {
        guard let window = previewWindow else { return }
        window.ignoresMouseEvents = true
        if followingSelection { window.orderOut(nil) }
        else { window.close() }
    }

    func presentFiles(_ items: [URL], followingSelection: Bool) {
        if nativeState == .open, let window = previewWindow {
            if previewItems != items {
                previewItems = items
                reloadNativePreview(window)
            }
            return
        }
        guard let preview = QLPreviewPanel.shared() else { return }
        previewItems = items
        focusForInteraction()
        if !isMainWindow { makeMain() }
        if previewWindow === preview {
            startPreviewEventMonitor()
            if !followingSelection { reloadNativePreview(preview) }
        }
        preview.ignoresMouseEvents = false
        if followingSelection {
            // Quick Look can wait synchronously for the initial item while opening.
            // Show the panel first, then load the selection through its in-place update path.
            isOpeningNativePreviewWithoutItems = true
            preview.orderFront(nil)
            isOpeningNativePreviewWithoutItems = false
            if previewWindow === preview { reloadNativePreview(preview) }
        } else {
            preview.makeKeyAndOrderFront(nil)
        }
        installNativeCloseButtonAction(for: preview)
    }

    private func reloadNativePreview(_ preview: QLPreviewPanel) {
        preview.reloadData()
        preview.currentPreviewItemIndex = 0
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { !previewItems.isEmpty }
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            previewWindow = panel
            panel.dataSource = self
            panel.delegate = self
            startPreviewEventMonitor()
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            stopPreviewEventMonitor()
            restoreNativeCloseButtonAction()
            panel.dataSource = nil
            panel.delegate = nil
            previewWindow = nil
            previewItems = []
            preview.nativeControlEnded { NSApp.isActive }
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        isOpeningNativePreviewWithoutItems ? 0 : previewItems.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard previewItems.indices.contains(index) else { return nil }
        return previewItems[index] as NSURL
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        guard settings.animation != .off, !isOpeningNativePreviewWithoutItems,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let url = item?.previewItemURL else { return .zero }
        return quickLookSources.screenFrame(for: url, in: self)
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        // Quick Look can continue receiving clicks during its closing transition.
        window.ignoresMouseEvents = true
        return true
    }

    func windowWillClose(_ notification: Notification) {
        stopPreviewEventMonitor()
        previewItems = []
    }

    private func installNativeCloseButtonAction(for preview: QLPreviewPanel) {
        guard let button = preview.standardWindowButton(.closeButton),
              nativeCloseButtonAction?.button !== button else { return }
        restoreNativeCloseButtonAction()
        // Quick Look's close button can start its animation without calling the window delegate.
        nativeCloseButtonAction = (button, button.target, button.action)
        button.target = self
        button.action = #selector(closeNativePreviewFromButton(_:))
    }

    private func restoreNativeCloseButtonAction() {
        guard let original = nativeCloseButtonAction else { return }
        nativeCloseButtonAction = nil
        guard original.button.target === self else { return }
        original.button.target = original.target
        original.button.action = original.action
    }

    @objc private func closeNativePreviewFromButton(_ sender: NSButton) {
        preview.close()
    }

    private func startPreviewEventMonitor() {
        guard previewEventMonitor == nil else { return }
        let events: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        previewEventMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            guard let self, let previewWindow else { return event }
            if event.type == .keyDown {
                return handleNativePreviewKey(event, from: event.window ?? NSApp.keyWindow) ? nil : event
            }
            return browserMouseEvent(event, duringZoomOf: previewWindow)
        }
    }

    func handleNativePreviewKey(_ event: NSEvent, from target: NSWindow?) -> Bool {
        // Keys queued during opening may still name the browser after Quick Look becomes key.
        guard let previewWindow, let command = previewKeyCommand?(event),
              target === previewWindow || (target === self && NSApp.keyWindow === previewWindow) else { return false }
        if !event.isARepeat {
            if command == .preview { togglePreview() }
            else { preview.close() }
        }
        return true
    }

    private func browserMouseEvent(_ event: NSEvent, duringZoomOf preview: QLPreviewPanel) -> NSEvent {
        // During its zoom, WindowServer can deliver clicks outside Quick Look's frame to it.
        let point = event.cgEvent?.unflippedLocation ?? NSEvent.mouseLocation
        if event.type == .leftMouseDown {
            forwardingPreviewClick = event.window === preview && !preview.frame.contains(point)
                && frame.contains(point) && isVisible && !ignoresMouseEvents
                && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: preview.windowNumber) == windowNumber
        }
        guard forwardingPreviewClick else { return event }
        if event.type == .leftMouseUp { forwardingPreviewClick = false }
        guard event.window !== self else { return event }
        return NSEvent.mouseEvent(with: event.type, location: convertPoint(fromScreen: point),
                                 modifierFlags: event.modifierFlags, timestamp: event.timestamp,
                                 windowNumber: windowNumber, context: nil, eventNumber: event.eventNumber,
                                 clickCount: event.clickCount, pressure: event.pressure) ?? event
    }

    private func stopPreviewEventMonitor() {
        if let previewEventMonitor { NSEvent.removeMonitor(previewEventMonitor) }
        previewEventMonitor = nil
        forwardingPreviewClick = false
    }

    // MARK: - Event Dispatch & Drag Tracking

    override func sendEvent(_ event: NSEvent) {
        let previousPanel = Self.dispatchingPanel
        let previousEvent = dispatchingEvent
        Self.dispatchingPanel = self
        dispatchingEvent = event
        defer {
            Self.dispatchingPanel = previousPanel
            dispatchingEvent = previousEvent
        }
        if event.type == .scrollWheel {
            historySwipe.dispatch(event) { super.sendEvent(event) }
            return
        }
        if event.type == .keyDown, handleKeyDown(event) { return }
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown {
            onMouseDown?()
        }
        if event.type == .rightMouseDown { onExplicitFocus?() }
        if handleHistoryEvent(event) { return }
        if event.type == .leftMouseDown {
            let point = event.locationInWindow
            let table = table(at: point, onHeader: onFileListHeaderPress)
            // Give the panel focus while the button is still down so this click can select the row.
            focusForInteraction()
            let unmodified = event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
            let onDisclosure = interactionTarget(FileDisclosureHitArea.Target.self, at: point) != nil
            let dragSource = fileDragSource(at: point, in: table)
            doubleClick.registerMouseDown(
                clickCount: event.clickCount,
                point: point,
                timestamp: event.timestamp,
                unmodified: unmodified,
                onDisclosure: onDisclosure,
                showsClipboard: tabs.showsClipboard,
                entryURL: dragSource?.browserEntryURL,
                browser: tabs.active.browser
            )
            if event.clickCount == 1, !event.modifierFlags.contains(.control),
               let source = dragSource {
                if source.entry?.canExpand == true, onDisclosure {
                    super.sendEvent(event)
                    return
                }
                if let table, tabs.active.browser.displayMode == .list {
                    selectFileRowOnPress(event, in: table, source: source)
                }
                let singleSelection = event.modifierFlags.intersection([.command, .option, .shift]).isEmpty
                let selectForwardedItem = forwardingPreviewClick && (table == nil || singleSelection) ? source.selectOnPress : nil
                switch trackFileDrag(from: event, source: source) {
                case .dragged:
                    doubleClick.reset()
                    return
                case .releasedWithoutEvent:
                    if table == nil {
                        if unmodified { source.selectOnPress?() }
                        return
                    }
                case .click:
                    break
                }
                // The file view never tracked the original press in Quick Look.
                if let selectForwardedItem { selectForwardedItem(); return }
            }
            if let slider = firstResponder as? NSSlider,
               !slider.bounds.contains(slider.convert(event.locationInWindow, from: nil)) {
                makeFirstResponder(nil)
            }
            if let table {
                // Let the table process the same click that ends field editing.
                if isEditingText { makeFirstResponder(table) }
                let localPoint = table.convert(event.locationInWindow, from: nil)
                if !event.modifierFlags.contains(.control), isBlankTablePoint(localPoint, in: table) {
                    if let target = interactionTarget(ColumnClickTarget.Target.self, at: event.locationInWindow) {
                        target.clearSelection()
                        return
                    }
                    if onEmptyTableClick?() == true { return }
                }
                if !event.modifierFlags.contains(.control) {
                    let consumedRelease = FileClickTracking.forwardToAppKit(event, isPressed: mouseTracking.isButtonDown) {
                        super.sendEvent(event)
                    }
                    if event.clickCount == 2, consumedRelease {
                        let releasePoint = (NSApp.currentEvent?.type == .leftMouseUp && NSApp.currentEvent?.window === self)
                            ? NSApp.currentEvent!.locationInWindow
                            : point
                        completeDoubleClick(at: releasePoint, timestamp: event.timestamp)
                    }
                    return
                }
            }
            super.sendEvent(event)
            return
        }
        if event.type == .leftMouseUp {
            if table(at: event.locationInWindow) != nil {
                // AppKit may deliver a deferred table press while dispatching the corresponding release.
                FileClickTracking.forwardToAppKit(event, isPressed: mouseTracking.isButtonDown) { super.sendEvent(event) }
            } else {
                super.sendEvent(event)
            }
            if event.clickCount == 2 {
                completeDoubleClick(at: event.locationInWindow, timestamp: event.timestamp)
            }
            return
        }
        super.sendEvent(event)
    }

    private func completeDoubleClick(at point: NSPoint, timestamp: TimeInterval) {
        let targetURL = fileDragSource(at: point, in: table(at: point))?.browserEntryURL
        doubleClick.completeIfNeeded(
            at: point,
            timestamp: timestamp,
            showsClipboard: tabs.showsClipboard,
            isEditingText: isEditingText,
            entryURL: targetURL,
            browser: tabs.active.browser
        )
    }

    func shouldIgnorePrimaryAction(for items: Set<URL>) -> Bool {
        doubleClick.shouldIgnorePrimaryAction(for: items, event: dispatchingEvent ?? NSApp.currentEvent)
    }

    private func selectFileRowOnPress(_ event: NSEvent, in table: NSTableView, source: FileDragTarget) {
        guard let select = source.selectOnPress, !isEditingText,
              event.modifierFlags.intersection([.command, .shift, .option]).isEmpty else { return }
        let tablePoint = table.convert(event.locationInWindow, from: nil)
        let row = table.row(at: tablePoint)
        guard row >= 0, !table.selectedRowIndexes.contains(row),
              !isBlankTablePoint(tablePoint, in: table) else { return }
        // Update the model and native highlight before drag tracking waits for movement or mouse-up.
        select()
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    private enum DragTrackingOutcome {
        case click, dragged, releasedWithoutEvent
    }

    private func trackFileDrag(from mouseDown: NSEvent, source: FileDragTarget) -> DragTrackingOutcome {
        // Track before the table or tile handles mouseDown so it can start dragging on the first movement.
        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp]
        let origin = mouseDown.locationInWindow
        while isVisible {
            let deadline = Date(timeIntervalSinceNow: FileClickTracking.checkInterval)
            guard let event = mouseTracking.nextEvent(mask, deadline, false) else {
                if !mouseTracking.isButtonDown() { return .releasedWithoutEvent }
                continue
            }
            if event.window !== self {
                // Drag tracking reads directly from the queue, before local event monitors run.
                guard forwardingPreviewClick, let previewWindow, event.window === previewWindow,
                      let original = mouseTracking.nextEvent(mask, .distantPast, true) else { return .releasedWithoutEvent }
                let routed = browserMouseEvent(original, duringZoomOf: previewWindow)
                guard routed.window === self else { return .releasedWithoutEvent }
                NSApp.postEvent(routed, atStart: true)
                continue
            }
            // Leave a normal mouseUp queued for the table or tile to finish the click.
            if event.type == .leftMouseUp {
                return .click
            }
            _ = mouseTracking.nextEvent(mask, .distantPast, true)
            let point = event.locationInWindow
            if hypot(point.x - origin.x, point.y - origin.y) >= PanelDoubleClickTracker.dragThreshold,
               source.beginDrag(with: event) {
                return .dragged
            }
        }
        return .releasedWithoutEvent
    }

    private func isBlankTablePoint(_ point: NSPoint, in table: NSTableView) -> Bool {
        let index = table.row(at: point)
        guard index >= 0 else { return true }
        if table.rowView(atRow: index, makeIfNecessary: false) == nil {
            return table.column(at: point) < 0
        }
        return table.selectableRowView(at: point) == nil
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        if keyAction?(event, isEditingText) == true { return true }
        // The menu bar app has no Edit menu to forward these to the field editor.
        guard let editor = firstResponder as? NSTextView, editor.isFieldEditor, !editor.hasMarkedText(),
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": editor.selectAll(nil)
        case "c": editor.copy(nil)
        case "v": editor.paste(nil)
        case "x": editor.cut(nil)
        default: return false
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleKeyDown(event) || super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }
}

extension NotchPanel: HistorySwipeHost {
    var swipeNavigation: PanelHistorySwipe.Navigation? {
        guard isVisible, !ignoresMouseEvents, attachedSheet == nil, NSEvent.isSwipeTrackingFromScrollEventsEnabled else { return nil }
        let tab = tabs.active
        let clipboard = tabs.showsClipboard
        let back = clipboard || tab.browser.canGoBack
        let forward = !clipboard && tab.browser.canGoForward
        guard back || forward else { return nil }
        return .init(tab: tab.id, destination: tab.browser.destination, clipboard: clipboard,
                     canGoBack: back, canGoForward: forward)
    }

    func navigateBySwipe(forward: Bool) {
        onMouseDown?()
        _ = onNavigateHistory?(forward)
    }

    func trackHistorySwipe(_ event: NSEvent, navigation: PanelHistorySwipe.Navigation,
                           update: @escaping (CGFloat, NSEvent.Phase, Bool) -> Bool) {
        event.trackSwipeEvent(options: [.lockDirection, .clampGestureAmount],
                              dampenAmountThresholdMin: navigation.canGoForward ? -1 : 0,
                              max: navigation.canGoBack ? 1 : 0) { amount, phase, complete, stop in
            stop.pointee = ObjCBool(update(amount, phase, complete))
        }
    }

    func horizontalScrollTarget(at point: NSPoint, forward: Bool) -> PanelHistorySwipe.HorizontalScrollTarget {
        guard let contentView else { return .none }
        let location = contentView.superview?.convert(point, from: nil) ?? point
        var current = contentView.hitTest(location)
        while let view = current {
            if let scrollView = view as? NSScrollView,
               canScrollHorizontally(scrollView, forward: forward) {
                return .scrollable
            }
            if view is QLPreviewView {
                return .deferred
            }
            current = view.superview
        }
        return .none
    }

    private func canScrollHorizontally(_ scrollView: NSScrollView, forward: Bool) -> Bool {
        guard let documentView = scrollView.documentView else { return false }
        let visible = scrollView.documentVisibleRect
        guard visible.width > 0 else { return false }
        let document = documentView.bounds
        let insets = scrollView.contentInsets
        let minX = document.minX - insets.left
        let maxX = document.maxX + insets.right
        guard maxX - minX > visible.width + 1 else { return false }
        return forward ? visible.maxX < maxX - 1 : visible.minX > minX + 1
    }

    func cancelPendingScroll(matching event: NSEvent) {
        // Closing an open scroll transaction avoids stalling subsequent vertical scrolls in SwiftUI scroll views.
        guard let source = event.cgEvent?.copy() else { return }
        source.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        source.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: 0)
        source.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: 0)
        source.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
        source.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: 0)
        source.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(CGScrollPhase.cancelled.rawValue))
        source.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
        if let cancelled = NSEvent(cgEvent: source) {
            super.sendEvent(cancelled)
        }
    }
}
