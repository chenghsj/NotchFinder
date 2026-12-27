import AppKit
import Carbon.HIToolbox

@MainActor
struct PanelFocusDesktop {
    struct Application {
        let isRunning: @MainActor () -> Bool
        let activate: @MainActor () -> Void
    }

    var isCurrentAppActive: () -> Bool
    var frontmostApplication: () -> Application?
    var activateCurrentApp: () -> Void
    var isMouseButtonDown: () -> Bool
    var isWindowTopmost: (_ panel: NSWindow, _ point: NSPoint) -> Bool
    var dragPasteboardHasFiles: (_ idleChangeCount: inout Int?) -> Bool = { idleChangeCount in
        let pasteboard = NSPasteboard(name: .drag)
        let current = pasteboard.changeCount
        guard let baseline = idleChangeCount else {
            idleChangeCount = current
            return false
        }
        guard current != baseline else { return false }
        return pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    static var live: Self {
        let isBundledApp = Bundle.main.bundleURL.pathExtension == "app"
        return Self(
            isCurrentAppActive: {
                guard isBundledApp else { return true }
                return NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            },
            frontmostApplication: {
                guard isBundledApp,
                      let app = NSWorkspace.shared.frontmostApplication,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                      app.activationPolicy == .regular,
                      !app.isTerminated else { return nil }
                return Application(
                    isRunning: { !app.isTerminated },
                    activate: {
                        NSApp.yieldActivation(to: app)
                        _ = app.activate(options: [])
                    }
                )
            },
            activateCurrentApp: {
                if isBundledApp { NSApp.activate() }
            },
            isMouseButtonDown: { NSEvent.pressedMouseButtons != 0 },
            isWindowTopmost: { panel, point in
                panel.frame.contains(point)
                    && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == panel.windowNumber
            }
        )
    }
}

@MainActor
final class NotchController: NSObject {
    private struct Display {
        let screen: NSScreen
        let notch: NotchGeometry?
        let trigger: NSRect?
    }

    let tabs: BrowserTabs
    let clipboardHistory: ClipboardHistory
    var browser: FileBrowser { tabs.active.browser }
    private let settings: NotchSettings
    private let shortcuts: PanelShortcuts
    private let focusDesktop: PanelFocusDesktop
    var openSettings: (() -> Void)?
    private var displays: [Display] = []
    private var panel: NotchPanel?
    private var currentDisplay: Display?
    private weak var foregroundPreferencesWindow: NSWindow?
    private var visibility = PanelVisibility()
    private var preferredPanelSize: CGSize
    private var sizeBeforeResize: CGSize?
    private lazy var notchDrop = NotchDropWindow(shelf: tabs.shelf)
    private let finderInstalls = FinderInstallMonitor()
    private var hoverTimer: Timer?
    private var isStarted = false
    private var isScreenAsleep = false
    private var previousApplication: PanelFocusDesktop.Application?
    private var focusedByHover = false
    private var pendingFocusRestore = false
    private var wasPointerInHoverFocusRegion = false
    private var hoverFocusSuppressedOrigin: NSPoint?
    private var idleDragChangeCount: Int?
    var isHoverPollingActive: Bool { hoverTimer != nil }
    var isPanelVisible: Bool { currentDisplay != nil }
    static let activeHoverInterval: TimeInterval = 0.05
    static let idleHoverInterval: TimeInterval = 0.25
    private(set) var hoverPollingInterval = NotchController.activeHoverInterval
    private var lastPolledPointer: NSPoint?
    private var pointerRestingSince: TimeInterval = 0
    private lazy var clipboardPaste = ClipboardPaste(history: clipboardHistory, desktop: .live, folder: { [weak self] in
        guard let self, browser.isBrowsingFolder else { return nil }
        let browser = browser
        return ClipboardPaste.Folder(available: browser.canPasteItems) { [weak self] urls in
            guard let self else { return }
            tabs.closeClipboard()
            browser.pasteItems(urls, cleanupInstaller: settings.cleansDiskImageAfterInstall)
        }
    }, dismissPanel: { [weak self] in self?.dismiss(restoreFocus: false) })

    init(settings: NotchSettings = NotchSettings(), shortcuts: PanelShortcuts = PanelShortcuts(),
         clipboardHistory: ClipboardHistory = ClipboardHistory(),
         focusDesktop: PanelFocusDesktop = .live) {
        self.settings = settings
        self.shortcuts = shortcuts
        self.clipboardHistory = clipboardHistory
        self.focusDesktop = focusDesktop
        tabs = BrowserTabs(initialDirectory: settings.startDirectory, initialSearch: settings.startSearch, settings: settings,
                           clipboardHistory: clipboardHistory)
        preferredPanelSize = settings.remembersSize
            ? NotchGeometry.savedPanelSize(in: settings.defaults) : NotchGeometry.defaultPanelSize
        super.init()
        browser.onPreview = { [weak self] items in self?.panel?.preview.show(items) }
        browser.onConfirmDeletion = { [weak self] origin, selection, requests in
            self?.confirmDeletion(from: origin, selection: selection, requests: requests)
        }
        tabs.onLeaveFileContent = { [weak self] in self?.panel?.preview.close() }
    }

    func start() {
        isStarted = true
        NSApp.appearance = settings.appearance.colorMode.appearance
        settings.colorModeDidChange = { NSApp.appearance = $0.appearance }
        settings.hoverPreferencesDidChange = { [weak self] in self?.updateHoverTimer() }
        finderInstalls.copyDidComplete = { [weak self] cleanup in
            await self?.browser.finishFinderInstall(cleanup)
        }
        settings.installerCleanupDidChange = { [weak self] in
            guard let self else { return }
            if settings.cleansDiskImageAfterInstall { finderInstalls.start() } else { finderInstalls.stop() }
        }
        if settings.cleansDiskImageAfterInstall { finderInstalls.start() }
        clipboardHistory.resumeIfEnabled()
        if settings.opensClipboardAtStartup { tabs.showClipboard() }
        updateDisplays()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateDisplays),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(workspaceDidActivateApplication(_:)),
                              name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(workspaceScreensDidSleep(_:)),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(workspaceScreensDidWake(_:)),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        for event in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            workspace.addObserver(self, selector: #selector(workspaceVolumeDidChange(_:)), name: event, object: nil)
        }

        updateHoverTimer()
    }

    func stop() {
        isStarted = false
        finderInstalls.stop()
        hoverTimer?.invalidate()
        hoverTimer = nil
    }

    private func updateHoverTimer() {
        let needsPolling = isStarted && !isScreenAsleep && (settings.hoverEnabled || currentDisplay != nil)
        guard needsPolling else {
            hoverTimer?.invalidate()
            hoverTimer = nil
            return
        }
        if currentDisplay != nil { hoverPollingInterval = Self.activeHoverInterval }
        if let hoverTimer {
            guard hoverTimer.timeInterval != hoverPollingInterval else { return }
            hoverTimer.invalidate()
        }
        // Sample pointer location without installing an event tap or a window over the menu bar.
        let timer = Timer(timeInterval: hoverPollingInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollHover(at: NSEvent.mouseLocation, now: ProcessInfo.processInfo.systemUptime)
            }
        }
        timer.tolerance = hoverPollingInterval / 5
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
        hoverTimer = timer
    }

    func pollHover(at pointer: NSPoint, now: TimeInterval) {
        updateHover(at: pointer)
        if pointer != lastPolledPointer {
            lastPolledPointer = pointer
            pointerRestingSince = now
        }
        // A resting pointer cannot reach the notch, so sample it less often until it moves.
        let idle = currentDisplay == nil && now - pointerRestingSince >= 1
            && !focusDesktop.isMouseButtonDown()
            && !displays.contains { $0.trigger?.contains(pointer) == true }
        hoverPollingInterval = idle ? Self.idleHoverInterval : Self.activeHoverInterval
        updateHoverTimer()
    }

    func showPanel(focus: Bool = false, takesKeyboard: Bool = true) {
        let pointer = NSEvent.mouseLocation
        if let display = displays.first(where: { $0.screen.frame.contains(pointer) }) ?? displays.first {
            if focus { recordExplicitFocus() }
            present(on: display, manually: true, bringToFront: focus, takesKeyboard: takesKeyboard)
            if focus { panel?.focusForInteraction() }
        }
    }

    func hidePanel() { dismiss() }

    func togglePanel() {
        if currentDisplay == nil {
            showPanel(focus: true)
        } else {
            dismiss()
        }
    }

    func toggleClipboard() {
        let wasVisible = currentDisplay != nil
        if wasVisible && tabs.showsClipboard {
            dismiss()
            return
        }
        if wasVisible { clipboardPaste.captureTarget() }
        tabs.showClipboard()
        showPanel(focus: true)
        if !wasVisible && clipboardHistory.isWaitingForAccess { clipboardHistory.refreshPreview() }
    }

    func prepareToShowPreferences() {
        panel?.preview.close()
        if !settings.panelPinned { dismiss(animated: false, restoreFocus: false) }
    }

    func setForegroundPreferencesWindow(_ window: NSWindow?) {
        if foregroundPreferencesWindow !== window { foregroundPreferencesWindow?.level = .normal }
        foregroundPreferencesWindow = window
        window?.level = .floating
        guard let panel, currentDisplay != nil else { return }
        if let window, window.isVisible {
            orderPanel(panel, behind: window)
        } else if panel.isVisible && !panel.preview.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private func orderPanel(_ panel: NotchPanel, behind preferencesWindow: NSWindow) {
        panel.order(.below, relativeTo: preferencesWindow.windowNumber)
    }

    var pinnedPanelPlacement: (frame: NSRect, visibleFrame: NSRect)? {
        guard settings.panelPinned, let panel, panel.isVisible, let currentDisplay else { return nil }
        return (panel.frame, currentDisplay.screen.visibleFrame)
    }

    func savePreferredSize() {
        if settings.remembersSize { NotchGeometry.savePanelSize(preferredPanelSize, in: settings.defaults) }
    }

    func restoreDefaultSize() {
        finishResize()
        preferredPanelSize = NotchGeometry.defaultPanelSize
        savePreferredSize()
        guard let panel, let currentDisplay, position(panel, on: currentDisplay, requestedSize: preferredPanelSize) else { return }
        panel.animatedContent.setExpanded(true, animated: false) { [weak self] in self?.browser.enableFileIcons() }
    }

    @objc private nonisolated func workspaceVolumeDidChange(_ notification: Notification) {
        let unmountedVolume = notification.name == NSWorkspace.didUnmountNotification
            ? notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL : nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.browser.sidebar.refreshVolumes()
            if let unmountedVolume {
                for tab in self.tabs.items { tab.browser.volumeDidUnmount(at: unmountedVolume) }
            }
        }
    }

    @objc private func workspaceDidActivateApplication(_ notification: Notification) {
        guard let active = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              active.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            pendingFocusRestore = false
            return
        }
        handleExternalApplicationActivated(at: NSEvent.mouseLocation)
    }

    func handleExternalApplicationActivated(at pointer: NSPoint) {
        let wasRestoring = pendingFocusRestore
        pendingFocusRestore = false
        focusedByHover = false
        previousApplication = nil
        setForegroundPreferencesWindow(nil)
        if !wasRestoring, let panel, let currentDisplay,
           panel.isTopWindow(at: pointer) || currentDisplay.trigger?.contains(pointer) == true {
            hoverFocusSuppressedOrigin = pointer
        }
    }

    @objc private func workspaceScreensDidSleep(_ notification: Notification) {
        isScreenAsleep = true
        updateHoverTimer()
    }

    @objc private func workspaceScreensDidWake(_ notification: Notification) {
        isScreenAsleep = false
        updateHoverTimer()
    }

    @objc private func updateDisplays() {
        finishResize()
        displays = NSScreen.screens.map { screen in
            let notch = NotchGeometry(screen: screen)
            let trigger = NotchGeometry.trigger(frame: screen.frame, visibleFrame: screen.visibleFrame, notch: notch)
            return Display(screen: screen, notch: notch, trigger: trigger)
        }
        if let current = currentDisplay {
            // Keep the panel where it is and leave its hover session alone. Presenting it again
            // would move it to the pointer's display and make it wait for the pointer to enter.
            let pointer = NSEvent.mouseLocation
            let index = Self.displayIndex(
                keeping: current.screen.displayID, among: displays.map(\.screen.displayID),
                pointerIndex: displays.firstIndex { $0.screen.frame.contains(pointer) }
            )
            guard let index, let panel else { return dismiss(suppressUntilExit: false, animated: false) }
            currentDisplay = displays[index]
            if position(panel, on: displays[index], requestedSize: preferredPanelSize) {
                panel.animatedContent.setExpanded(true, animated: false) { [weak self] in
                    self?.browser.enableFileIcons()
                }
            }
        } else {
            visibility.didHide(suppressUntilExit: false)
        }
    }

    /// Picks where a visible panel belongs after the displays change: its own display, else the pointer's, else the first.
    nonisolated static func displayIndex(keeping current: CGDirectDisplayID?, among displays: [CGDirectDisplayID?],
                                         pointerIndex: Int?) -> Int? {
        if let current, let index = displays.firstIndex(of: current) { return index }
        if let pointerIndex, displays.indices.contains(pointerIndex) { return pointerIndex }
        return displays.isEmpty ? nil : 0
    }

    func updateHover(at pointer: NSPoint) {
        let display = currentDisplay ?? displays.first { $0.trigger?.contains(pointer) == true }
        let mouseDown = focusDesktop.isMouseButtonDown()
        if !mouseDown {
            idleDragChangeCount = NSPasteboard(name: .drag).changeCount
            notchDrop.mouseIsUp(now: ProcessInfo.processInfo.systemUptime)
        }
        let insideTrigger = (settings.hoverEnabled || currentDisplay != nil) && display?.trigger?.contains(pointer) == true
        let filesOverNotch = mouseDown && insideTrigger && !notchDrop.isVisible
            && focusDesktop.dragPasteboardHasFiles(&idleDragChangeCount)
        let draggingFiles = filesOverNotch && currentDisplay == nil
        if filesOverNotch, currentDisplay != nil, let trigger = display?.trigger {
            tabs.shelf.isVisible = true
            notchDrop.show(over: trigger)
        }
        let trackingEvents = RunLoop.main.currentMode == .eventTracking
        let automaticHide = settings.autoHide && !settings.panelPinned && panel?.attachedSheet == nil
        let overPanelWindow: () -> Bool = { [weak self] in
            guard let panel = self?.panel else { return false }
            return panel.isTopWindow(at: pointer)
        }
        let event = visibility.update(PanelVisibility.Sample(
            now: ProcessInfo.processInfo.systemUptime,
            insideTrigger: insideTrigger,
            insideAnyTrigger: displays.contains { $0.trigger?.contains(pointer) == true },
            insidePanel: currentDisplay != nil && panel?.frame.insetBy(dx: -5, dy: -5).contains(pointer) == true,
            mouseDown: mouseDown,
            draggingFiles: draggingFiles,
            trackingEvents: trackingEvents,
            resizing: sizeBeforeResize != nil,
            editing: browser.editing != nil || browser.inspectedItems != nil,
            previewVisible: panel?.preview.isVisible == true,
            automaticHide: automaticHide,
            showDelay: settings.hoverDelay,
            hideDelay: settings.hideDelay
        ), pointerIsOverPanelWindow: overPanelWindow)

        switch event {
        case .show:
            if let display {
                if draggingFiles {
                    if tabs.showsClipboard { tabs.closeClipboard() }
                    tabs.shelf.isVisible = true
                }
                present(on: display, manually: false)
                if draggingFiles, let trigger = display.trigger { notchDrop.show(over: trigger) }
                wasPointerInHoverFocusRegion = true
                hoverFocusSuppressedOrigin = nil
                if let panel, !mouseDown, !trackingEvents { focusPanelFromHover(panel) }
            }
        case .hide(let suppressUntilExit):
            dismiss(suppressUntilExit: suppressUntilExit)
        case nil:
            guard let panel, let currentDisplay else {
                wasPointerInHoverFocusRegion = false
                return
            }
            let inRegion = overPanelWindow() || currentDisplay.trigger?.contains(pointer) == true
            let enteredRegion = inRegion && !wasPointerInHoverFocusRegion
            wasPointerInHoverFocusRegion = inRegion
            if inRegion {
                if let origin = hoverFocusSuppressedOrigin,
                   hypot(pointer.x - origin.x, pointer.y - origin.y) >= 4 {
                    hoverFocusSuppressedOrigin = nil
                }
                if !mouseDown, !trackingEvents, hoverFocusSuppressedOrigin == nil,
                   enteredRegion || !focusDesktop.isCurrentAppActive() || pendingFocusRestore
                    || (!panel.isKeyWindow && !panel.preview.isVisible) {
                    focusPanelFromHover(panel)
                }
            } else {
                hoverFocusSuppressedOrigin = nil
                if !automaticHide, !mouseDown, !trackingEvents,
                   !panel.frame.insetBy(dx: -5, dy: -5).contains(pointer) {
                    restorePreviousApplicationIfNeeded(onlyIfHovered: true)
                }
            }
        }
    }

    private func canFocusPanelOnHover(_ panel: NotchPanel) -> Bool {
        currentDisplay != nil && panel.isVisible && !panel.ignoresMouseEvents
            && foregroundPreferencesWindow == nil && panel.attachedSheet == nil
            && NSApp.modalWindow == nil && sizeBeforeResize == nil
    }

    private func focusPanelFromHover(_ panel: NotchPanel) {
        guard canFocusPanelOnHover(panel) else { return }
        if !focusDesktop.isCurrentAppActive() || pendingFocusRestore {
            if previousApplication == nil {
                previousApplication = focusDesktop.frontmostApplication()
            }
            clipboardPaste.captureTarget()
            focusedByHover = true
            pendingFocusRestore = false
            focusDesktop.activateCurrentApp()
            if !panel.isKeyWindow { panel.makeKey() }
        } else if !panel.isKeyWindow && !panel.preview.isVisible && NSApp.keyWindow == nil {
            panel.makeKey()
        }
    }

    private func recordExplicitFocus() {
        if (!focusDesktop.isCurrentAppActive() || pendingFocusRestore) && previousApplication == nil {
            previousApplication = focusDesktop.frontmostApplication()
        }
        focusedByHover = false
        pendingFocusRestore = false
        hoverFocusSuppressedOrigin = nil
    }

    private func restorePreviousApplicationIfNeeded(onlyIfHovered: Bool) {
        if onlyIfHovered {
            guard focusedByHover,
                  let panel,
                  !panel.isEditingText,
                  browser.editing == nil,
                  !panel.preview.isVisible,
                  panel.attachedSheet == nil else { return }
        }
        let target = previousApplication
        previousApplication = nil
        focusedByHover = false
        hoverFocusSuppressedOrigin = nil
        guard foregroundPreferencesWindow == nil,
              NSApp.modalWindow == nil,
              focusDesktop.isCurrentAppActive(),
              let target,
              target.isRunning() else { return }
        pendingFocusRestore = true
        target.activate()
    }

    private func present(on display: Display, manually: Bool, bringToFront: Bool = false, takesKeyboard: Bool = true) {
        let panel = panel ?? makePanel()
        self.panel = panel
        let opening = currentDisplay == nil
        if opening {
            clipboardPaste.captureTarget()
            if !settings.remembersSize { preferredPanelSize = NotchGeometry.defaultPanelSize }
        }
        currentDisplay = display
        updateHoverTimer()
        visibility.didShow(manually: manually)
        tabs.setPanelVisible(true)

        let frameChanged = position(panel, on: display, requestedSize: preferredPanelSize)
        let content = panel.animatedContent

        let wasVisible = panel.isVisible
        if !wasVisible { content.prepareForReveal() }
        if !bringToFront, let foregroundPreferencesWindow, foregroundPreferencesWindow.isVisible {
            orderPanel(panel, behind: foregroundPreferencesWindow)
        } else {
            panel.orderFrontRegardless()
            if opening && takesKeyboard && (manually || !focusDesktop.isMouseButtonDown()) { panel.makeKey() }
        }
        panel.startHistoryEventMonitor()
        if opening || frameChanged || !wasVisible {
            content.setExpanded(true, animated: opening, speed: settings.animation) { [weak self] in
                self?.browser.enableFileIcons()
            }
        }
    }

    private func dismiss(suppressUntilExit: Bool = true, animated: Bool = true, restoreFocus: Bool = true) {
        guard currentDisplay != nil, let panel else { return }
        if let sheet = panel.attachedSheet { panel.endSheet(sheet, returnCode: .cancel) }
        finishResize()
        currentDisplay = nil
        notchDrop.orderOut(nil)
        wasPointerInHoverFocusRegion = false
        hoverFocusSuppressedOrigin = nil
        updateHoverTimer()
        tabs.setPanelVisible(false)
        settings.panelPinned = false
        visibility.didHide(suppressUntilExit: suppressUntilExit)
        panel.preview.close()
        if restoreFocus {
            restorePreviousApplicationIfNeeded(onlyIfHovered: false)
        } else {
            previousApplication = nil
            focusedByHover = false
        }

        panel.animatedContent.setExpanded(false, animated: animated, speed: settings.animation) { [weak panel] in
            panel?.orderOut(nil)
        }
    }

    /// Uncovers the windows below so the files can be dropped there. The drag continues without the panel.
    func shelfDragMoved(to point: NSPoint) {
        guard let panel, let currentDisplay, settings.autoHide, !settings.panelPinned,
              !panel.frame.insetBy(dx: -5, dy: -5).contains(point),
              currentDisplay.trigger?.contains(point) != true else { return }
        dismiss(suppressUntilExit: false)
    }

    private func fileDragEnded() {
        visibility.fileDragEnded(now: ProcessInfo.processInfo.systemUptime, hideDelay: settings.hideDelay,
                                 automaticHide: settings.autoHide && !settings.panelPinned)
    }

    @discardableResult
    private func position(_ panel: NotchPanel, on display: Display, requestedSize: CGSize) -> Bool {
        let frame = NotchGeometry.panelFrame(on: display.screen, notch: display.notch, requestedSize: requestedSize)
        let frameChanged = frame != panel.frame
        if frameChanged { panel.setFrame(frame, display: false) }
        panel.animatedContent.collapsedCenterX = (display.notch?.centerX ?? frame.midX) - frame.minX
        panel.animatedContent.collapsedWidth = display.notch?.width ?? 116
        return frameChanged
    }

    private func beginResize() {
        guard sizeBeforeResize == nil, currentDisplay != nil, let panel else { return }
        sizeBeforeResize = panel.frame.size
        panel.animatedContent.setExpanded(true, animated: false) { [weak self] in
            self?.browser.enableFileIcons()
        }
    }

    private func resize(by delta: CGSize) {
        guard let initial = sizeBeforeResize, let display = currentDisplay, let panel else { return }
        let size = CGSize(width: initial.width + 2 * delta.width, height: initial.height - delta.height)
        if position(panel, on: display, requestedSize: size) {
            panel.animatedContent.fitExpandedPanel()
        }
    }

    private func finishResize() {
        guard let initial = sizeBeforeResize, let panel else { return }
        sizeBeforeResize = nil
        let size = panel.frame.size
        if size != initial {
            preferredPanelSize = size
            savePreferredSize()
            panel.invalidateShadow()
        }
    }

    private func dispatchShortcut(_ event: NSEvent, editingText: Bool) -> Bool {
        guard let command = shortcuts.command(for: event) else {
            return !editingText && handleGalleryArrow(event)
        }
        if editingText, event.modifierFlags.intersection([.command, .control]).isEmpty,
           event.charactersIgnoringModifiers?.unicodeScalars.contains(where: {
               !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
           }) == true {
            return false
        }
        if editingText, (panel?.firstResponder as? NSTextView)?.hasMarkedText() == true {
            return false
        }
        let searchEditor = editingText ? panel?.searchEditor : nil
        if let searchEditor, command == .close, panel?.preview.isVisible != true {
            if !event.isARepeat {
                let search = tabs.activeSearch
                search.clearOrHide()
                // Typing and clearing in one update can leave SwiftUI with the
                // original empty query and no reason to redraw the field editor.
                if search.isVisible { searchEditor.string = search.query }
            }
            return true
        }
        let goFromSearch = command == .goToFolder && searchEditor != nil
            && (browser.editing == nil || browser.editing == .goToFolder)
        if editingText && command != .close && command != .settings && command != .filter && !goFromSearch {
            let usesModifier = !event.modifierFlags.intersection([.command, .control]).isEmpty
            if !command.isTabCommand || !usesModifier { return false }
        }
        if goFromSearch, !event.isARepeat {
            // End editing before removing the clipboard view and reusing the window's field editor.
            panel?.makeFirstResponder(nil)
        }
        if tabs.showsClipboard {
            switch command {
            case .close:
                if !event.isARepeat { tabs.closeClipboard() }
                return true
            case .reload:
                if !event.isARepeat { clipboardHistory.refreshPreview() }
                return true
            case .goToFolder, .paste:
                if event.isARepeat || (command == .paste && !browser.canPasteItems) { return true }
                tabs.closeClipboard()
            case .back, .forward, .parent, .togglePanel, .settings, .pin, .filter, .newTab, .closeTab, .nextTab, .previousTab:
                break
            default:
                return false
            }
        }
        let selection = browser.selection
        if command == .preview && selection.isEmpty && panel?.preview.isVisible != true { return false }
        if event.isARepeat { return true }
        switch command {
        case .togglePanel, .openClipboard: return false
        case .settings: showSettings()
        case .close: closeOrCancel()
        case .pin: settings.panelPinned.toggle()
        case .back: tabs.goBack()
        case .forward: tabs.goForward()
        case .parent: tabs.goUp()
        case .goToFolder: startEditing(.goToFolder)
        case .filter:
            panel?.focusForInteraction()
            if shortcuts.isSearchToggle(event) { tabs.activeSearch.toggle() }
            else if let searchEditor { searchEditor.selectAll(nil) }
            else { tabs.activeSearch.focus() }
        case .reload: browser.reload()
        case .toggleHidden: browser.setShowsHidden(!browser.showsHidden)
        case .open: browser.openItems(selection)
        case .preview:
            panel?.togglePreview()
        case .getInfo:
            browser.showInfo(selection)
        case .selectAll: browser.selectAll()
        case .copy: browser.copyItems(selection)
        case .paste: browser.pasteItems(cleanupInstaller: settings.cleansDiskImageAfterInstall)
        case .duplicate: browser.duplicateItems(selection)
        case .copyPath: browser.copyPaths(selection)
        case .reveal: browser.revealInFinder(selection)
        case .rename:
            if !browser.showsTrash, selection.count == 1, let item = selection.first { startEditing(.rename(item)) }
            else if case let items = browser.batchRenameTargets(selection), !items.isEmpty { startEditing(.renameItems(items)) }
        case .newFolder:
            if !browser.showsTrash { startEditing(.createFolder) }
        case .newTag:
            if !browser.showsTrash { startEditing(.createTag(selection)) }
        case .trash:
            if browser.showsTrash {
                if browser.canPutBack(selection) { browser.putBackItems(selection) }
            } else {
                browser.trashItems(selection)
            }
        case .deleteImmediately:
            browser.requestDeleteImmediately(selection)
        case .newTab: tabs.add()
        case .closeTab:
            if tabs.items.count > 1 { tabs.close(tabs.active.id) }
            else { closeOrCancel() }
        case .nextTab: tabs.cycle(forward: true)
        case .previousTab: tabs.cycle(forward: false)
        case .undo: browser.replayFileOperation(.undo)
        case .redo: browser.replayFileOperation(.redo)
        case .moveHere: browser.moveItemsHere()
        case .showIcons, .showList, .showColumns, .showGallery:
            if let mode = command.displayMode { browser.setDisplayMode(mode) }
        }
        return true
    }

    private func startEditing(_ request: BrowserEdit) {
        panel?.focusForInteraction()
        browser.beginEditing(request)
    }

    private func handleGalleryArrow(_ event: NSEvent) -> Bool {
        guard !tabs.showsClipboard, panel?.preview.isVisible != true, !(panel?.firstResponder is NSSlider),
              event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty else { return false }
        switch Int(event.keyCode) {
        case kVK_LeftArrow: return browser.moveGallerySelection(by: -1) || browser.moveIconSelection(columns: -1, rows: 0)
        case kVK_RightArrow: return browser.moveGallerySelection(by: 1) || browser.moveIconSelection(columns: 1, rows: 0)
        case kVK_UpArrow: return browser.moveIconSelection(columns: 0, rows: -1)
        case kVK_DownArrow: return browser.moveIconSelection(columns: 0, rows: 1)
        default: return false
        }
    }

    private func closeOrCancel() {
        if panel?.preview.isVisible == true { panel?.preview.close(animated: true) }
        else if browser.inspectedItems != nil { browser.dismissInfo() }
        else if browser.editing != nil { browser.cancelEditing() }
        else if tabs.showsClipboard { tabs.closeClipboard() }
        else { dismiss() }
    }

    private func updateOpenPreview() {
        panel?.preview.selectionDidChange { [weak self] in
            guard let self, !tabs.showsClipboard else { return [] }
            return browser.entries(matching: browser.selection)
        }
    }

    private func showSettings() {
        openSettings?()
    }

    private func confirmDeletion(from origin: FileBrowser, selection: TrashRemovalRequest.Selection,
                                 requests: [TrashRemovalRequest]) {
        guard origin === browser, let panel, panel.isVisible, panel.attachedSheet == nil else { return }
        panel.preview.close()
        panel.focusForInteraction()

        let alert = NSAlert()
        alert.alertStyle = .warning
        let buttonTitle: String
        switch selection {
        case .items:
            let items = requests.flatMap(\.items)
            if items.count == 1, let single = items.first {
                alert.messageText = L10n.text("要立即刪除「%@」嗎？", single.name)
            } else {
                alert.messageText = L10n.text("要立即刪除這 %@ 個項目嗎？", items.count.formatted(.number.locale(L10n.locale)))
            }
            alert.informativeText = L10n.text("所選項目將立即永久刪除。此操作無法復原。")
            buttonTitle = L10n.text("立即刪除")
        case .emptyTrash:
            alert.messageText = L10n.text("要清空垃圾桶嗎？")
            alert.informativeText = L10n.text("這會永久刪除本機垃圾桶中的所有項目，包括隱藏項目及你已鎖定的 App。此操作無法復原。")
            buttonTitle = L10n.text("清空垃圾桶")
        }
        let delete = alert.addButton(withTitle: buttonTitle)
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        alert.addButton(withTitle: L10n.text("取消")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            if case .emptyTrash(let directory) = selection { self?.tabs.navigate(to: directory) }
            origin.deleteConfirmed(requests)
        }
    }

    private func makePanel() -> NotchPanel {
        let panel = NotchPanel(rootView: BrowserPanel(
            tabs: tabs,
            settings: settings,
            quickLookSources: QuickLookSources(),
            close: { [weak self] in self?.closeOrCancel() },
            openSettings: { [weak self] in self?.showSettings() },
            confirmEmptyTrash: { [weak self] in
                guard let browser = self?.browser, let directory = browser.sidebar.trashDirectory else { return }
                browser.requestDeletion(.emptyTrash(directory))
            },
            onFileSelectionChange: { [weak self] in self?.updateOpenPreview() },
            clipboardPaste: clipboardPaste,
            resizeHandle: PanelResizeHandle(
                begin: { [weak self] in self?.beginResize() },
                update: { [weak self] delta in self?.resize(by: delta) },
                end: { [weak self] in self?.finishResize() }
            ),
            onFileDragEnded: { [weak self] in self?.fileDragEnded() },
            onShelfDragMoved: { [weak self] in self?.shelfDragMoved(to: $0) }
        ))
        panel.beforeActivating = { [weak self] in self?.clipboardPaste.captureTarget() }
        panel.onExplicitFocus = { [weak self] in self?.recordExplicitFocus() }
        panel.isWindowTopmost = focusDesktop.isWindowTopmost
        panel.isInsideTrigger = { [weak self] point in
            self?.currentDisplay?.trigger?.contains(point) == true
        }
        panel.animatedContent.onPointerHover = { [weak self] in
            guard let self, isStarted, !isScreenAsleep else { return }
            updateHover(at: NSEvent.mouseLocation)
        }
        panel.auxiliaryHistoryKeyAction = { [weak self] event in
            guard let self, currentDisplay != nil, shortcuts.recording == nil,
                  let command = shortcuts.command(for: event),
                  command == .back || command == .forward else { return false }
            if !event.isARepeat {
                if command == .forward { tabs.goForward() }
                else { tabs.goBack() }
            }
            return true
        }
        panel.onEmptyTableClick = { [weak self] in
            guard let self, !tabs.showsClipboard else { return false }
            browser.selectItems([])
            return true
        }
        panel.onMouseDown = { [weak self] in self?.visibility.didInteract() }
        panel.onFileListHeaderPress = { [weak self] in
            guard let self, !tabs.showsClipboard, browser.displayMode == .list else { return }
            settings.beginCustomizingFileListColumns(for: browser.destination)
        }
        panel.onNavigateHistory = { [weak self] forward in
            guard let self, currentDisplay != nil else { return false }
            if forward { tabs.goForward() }
            else { tabs.goBack() }
            return true
        }
        panel.title = "Notch Finder"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.keyAction = { [weak self] event, editingText in
            self?.dispatchShortcut(event, editingText: editingText) == true
        }
        panel.previewKeyCommand = { [weak self] event in
            guard let command = self?.shortcuts.command(for: event), command == .preview || command == .close else {
                return nil
            }
            return command
        }
        panel.onDismiss = { [weak self] in
            guard let self else { return }
            if self.browser.editing != nil || self.browser.inspectedItems != nil || self.panel?.preview.isVisible == true
                || self.shortcuts[.close].matches(PanelCommand.close.defaultShortcut) {
                self.closeOrCancel()
            }
        }
        return panel
    }
}

private extension NSScreen {
    /// Stays the same for a display while AppKit replaces its NSScreen object.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
