import AppKit
import Testing
@testable import NotchFinder

extension AppKitTests.NotchPanelHistoryTests {
@Test func historyGesturesAndSideButtonsNavigateDisplayedTab() throws {
    let app = NSApplication.shared
    let windows = Set(app.windows.map(ObjectIdentifier.init))
    let appearance = app.appearance
    defer { app.appearance = appearance }
    let suite = "local.notchfinder.panel-history-tests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let previous = root.appendingPathComponent("Previous", isDirectory: true).standardizedFileURL
    let next = root.appendingPathComponent("Next", isDirectory: true).standardizedFileURL
    for folder in [previous, next] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    let settings = NotchSettings(defaults: defaults)
    settings.hoverEnabled = false
    settings.autoHide = false
    settings.animation = .off
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: root.appending(path: "history.plist"))
    let controller = NotchController(settings: settings, shortcuts: PanelShortcuts(defaults: defaults), clipboardHistory: clipboard)
    controller.start()
    controller.showPanel()
    let panel = try #require(app.windows.first {
        !windows.contains(ObjectIdentifier($0)) && $0.title == "Notch Finder" && $0.isVisible
    })
    defer {
        controller.prepareToShowPreferences()
        controller.stop()
        panel.orderOut(nil)
    }

    let firstTab = controller.tabs.active
    controller.tabs.navigate(to: previous)
    controller.tabs.add()
    controller.tabs.navigate(to: next)

    func send(_ button: UInt32, type: CGEventType = .otherMouseDown) throws {
        let mouseButton = try #require(CGMouseButton(rawValue: button))
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero,
                                         mouseButton: mouseButton))
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        let mouse = try #require(NSEvent(cgEvent: event))
        #expect(mouse.buttonNumber == Int(button))
        panel.sendEvent(mouse)
    }

    try send(2)
    #expect(controller.browser.directory == next)
    try send(3, type: .otherMouseUp)
    #expect(controller.browser.directory == next)
    try send(3)
    try #require(controller.browser.directory == previous)
    try send(4)
    #expect(controller.browser.directory == next)
    try send(4)
    #expect(controller.browser.directory == next)
    #expect(firstTab.browser.directory == previous)

    panel.sendEvent(HistorySwipeEvent(deltaX: 1))
    try #require(controller.browser.directory == previous)
    panel.sendEvent(HistorySwipeEvent(deltaX: 0))
    #expect(controller.browser.directory == previous)
    panel.sendEvent(HistorySwipeEvent(deltaX: -1))
    #expect(controller.browser.directory == next)

    panel.scrollWheel(with: HistoryScrollEvent(dx: 0, dy: 20))
    panel.scrollWheel(with: HistoryScrollEvent(dx: 20, phase: .changed))
    panel.scrollWheel(with: HistoryScrollEvent(dx: 20, outcome: .cancelled))
    panel.scrollWheel(with: HistoryScrollEvent(dx: 20, phase: []))
    #expect(controller.browser.directory == next)

    // A trackpad can begin at rest and deliver the first movement in a changed event.
    panel.scrollWheel(with: HistoryScrollEvent(dx: 0))
    panel.scrollWheel(with: HistoryScrollEvent(dx: 20, phase: .changed))
    let swipingEnabled = NSEvent.isSwipeTrackingFromScrollEventsEnabled
    #expect(controller.browser.directory == (swipingEnabled ? previous : next))
    panel.scrollWheel(with: HistoryScrollEvent(dx: -20))
    #expect(controller.browser.directory == next)
    #expect(firstTab.browser.directory == previous)

    // Snapped-back or zero-amount scroll swipes must not navigate even when tracking completes.
    panel.scrollWheel(with: HistoryScrollEvent(dx: 20, steps: [
        (0.4, .cancelled, false),
        (0, [], true)
    ]))
    #expect(controller.browser.directory == next)
    panel.scrollWheel(with: HistoryScrollEvent(dx: 20, steps: [
        (0, .ended, false),
        (0, [], true)
    ]))
    #expect(controller.browser.directory == next)

    // Committed swipe navigates immediately on phase == .ended without waiting for isComplete.
    panel.scrollWheel(with: HistoryScrollEvent(dx: 20))
    try #require(controller.browser.directory == (swipingEnabled ? previous : next))
    if swipingEnabled {
        let forward = HistoryScrollEvent(dx: -20, steps: [
            (-0.3, .ended, false),
            (-1, [], true)
        ])
        panel.scrollWheel(with: forward)
        #expect(controller.browser.directory == next)
        #expect(forward.deliveredSteps == 1)
        #expect(forward.didStop)
    }

    // Forward swipe must not dismiss Clipboard; only Back closes Clipboard and stays on next.
    controller.tabs.showClipboard()
    panel.scrollWheel(with: HistoryScrollEvent(dx: -20))
    #expect(controller.tabs.showsClipboard)
    try send(4)
    #expect(controller.tabs.showsClipboard)
    try send(3)
    #expect(!controller.tabs.showsClipboard)
    #expect(controller.browser.directory == next)
}

@MainActor
@Test func localHistoryMonitorConsumesWindowBoundEventsWithoutDoubleNavigation() throws {
    let app = NSApplication.shared
    let windows = Set(app.windows.map(ObjectIdentifier.init))
    let appearance = app.appearance
    defer { app.appearance = appearance }
    let suite = "local.notchfinder.panel-monitor-once-tests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appendingPathComponent("First", isDirectory: true).standardizedFileURL
    let previous = root.appendingPathComponent("Previous", isDirectory: true).standardizedFileURL
    let next = root.appendingPathComponent("Next", isDirectory: true).standardizedFileURL
    for folder in [first, previous, next] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    let settings = NotchSettings(defaults: defaults)
    settings.hoverEnabled = false
    settings.autoHide = false
    settings.animation = .off
    settings.startupFolder = .custom
    settings.customFolder = first.path
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: root.appending(path: "history.plist"))
    let focusDesktop = PanelFocusDesktop(
        isCurrentAppActive: { true },
        frontmostApplication: { nil },
        activateCurrentApp: {},
        isMouseButtonDown: { false },
        isWindowTopmost: { window, point in window.frame.contains(point) }
    )
    let controller = NotchController(settings: settings, shortcuts: PanelShortcuts(defaults: defaults),
                                     clipboardHistory: clipboard, focusDesktop: focusDesktop)
    controller.start()
    controller.showPanel(focus: true)
    let panel = try #require(app.windows.compactMap { $0 as? NotchPanel }.first {
        !windows.contains(ObjectIdentifier($0)) && $0.title == "Notch Finder" && $0.isVisible
    })
    let insidePanel = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
    panel.currentMouseLocation = { insidePanel }
    defer {
        controller.prepareToShowPreferences()
        controller.stop()
        panel.orderOut(nil)
    }

    controller.tabs.navigate(to: previous)
    controller.tabs.navigate(to: next)
    try #require(controller.browser.directory == next)

    let localInsideWindow = panel.convertPoint(fromScreen: insidePanel)
    let backClick = WindowBoundOtherMouseEvent(
        window: panel, location: localInsideWindow, button: 3, type: .otherMouseDown
    )
    app.sendEvent(backClick)
    #expect(controller.browser.directory == previous)

    let forwardClick = WindowBoundOtherMouseEvent(
        window: panel, location: localInsideWindow, button: 4, type: .otherMouseDown
    )
    app.sendEvent(forwardClick)
    #expect(controller.browser.directory == next)

    app.sendEvent(HistorySwipeEvent(deltaX: 1, window: panel))
    #expect(controller.browser.directory == previous)
    app.sendEvent(HistorySwipeEvent(deltaX: -1, window: panel))
    #expect(controller.browser.directory == next)

    controller.tabs.showClipboard()
    app.sendEvent(WindowBoundOtherMouseEvent(
        window: panel, location: localInsideWindow, button: 4, type: .otherMouseDown
    ))
    #expect(controller.tabs.showsClipboard)
    app.sendEvent(WindowBoundOtherMouseEvent(
        window: panel, location: localInsideWindow, button: 3, type: .otherMouseDown
    ))
    #expect(!controller.tabs.showsClipboard)
    #expect(controller.browser.directory == next)
}

@MainActor
@Test func localMonitorHandlesSideButtonsSwipesAndAuxiliaryShortcutsWithoutPriorClick() throws {
    let app = NSApplication.shared
    let windows = Set(app.windows.map(ObjectIdentifier.init))
    let appearance = app.appearance
    defer { app.appearance = appearance }
    let suite = "local.notchfinder.panel-local-monitor-tests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let previous = root.appendingPathComponent("Previous", isDirectory: true).standardizedFileURL
    let next = root.appendingPathComponent("Next", isDirectory: true).standardizedFileURL
    for folder in [previous, next] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    let settings = NotchSettings(defaults: defaults)
    settings.hoverEnabled = false
    settings.autoHide = false
    settings.animation = .off
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: root.appending(path: "history.plist"))
    let shortcuts = PanelShortcuts(defaults: defaults)
    let focusDesktop = PanelFocusDesktop(
        isCurrentAppActive: { false },
        frontmostApplication: { nil },
        activateCurrentApp: {},
        isMouseButtonDown: { false },
        isWindowTopmost: { window, point in window.frame.contains(point) }
    )
    let controller = NotchController(settings: settings, shortcuts: shortcuts,
                                     clipboardHistory: clipboard, focusDesktop: focusDesktop)
    controller.start()
    defer {
        settings.panelPinned = false
        controller.prepareToShowPreferences()
        controller.stop()
    }
    controller.showPanel()
    let panel = try #require(app.windows.compactMap { $0 as? NotchPanel }.first {
        !windows.contains(ObjectIdentifier($0)) && $0.title == "Notch Finder" && $0.isVisible
    })

    controller.tabs.navigate(to: previous)
    controller.tabs.navigate(to: next)
    #expect(controller.browser.directory == next)

    let insidePanel = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
    let localInsideWindow = panel.convertPoint(fromScreen: insidePanel)

    func makeSideMouseEvent(button: Int, type: NSEvent.EventType = .otherMouseDown,
                            windowNumber: Int, location: NSPoint) throws -> NSEvent {
        let cgButton = try #require(CGMouseButton(rawValue: UInt32(button)))
        let cgType: CGEventType = type == .otherMouseUp ? .otherMouseUp : .otherMouseDown
        let screenHeight = NSScreen.screens.first?.frame.height ?? 1000
        let cgPoint = windowNumber == 0
            ? CGPoint(x: location.x, y: screenHeight - location.y)
            : CGPoint(x: location.x, y: location.y)
        let cg = try #require(CGEvent(mouseEventSource: nil, mouseType: cgType,
                                      mouseCursorPosition: cgPoint, mouseButton: cgButton))
        cg.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        if windowNumber != 0 {
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowNumber))
        }
        let base = try #require(NSEvent(cgEvent: cg))
        if windowNumber == 0 { return base }
        // Build an NSEvent bound to the target window while preserving buttonNumber via CGEvent when possible.
        return base
    }

    // Window-unassigned side button event over the panel navigates without prior click.
    let backUnassigned = try makeSideMouseEvent(button: 3, windowNumber: 0, location: insidePanel)
    #expect(panel.filterLocalHistoryEvent(backUnassigned, mouseLocation: insidePanel) == nil)
    #expect(controller.browser.directory == previous)

    // Matching release is consumed cleanly without navigating again.
    let releaseEvent = try makeSideMouseEvent(button: 3, type: .otherMouseUp, windowNumber: 0, location: insidePanel)
    #expect(panel.filterLocalHistoryEvent(releaseEvent, mouseLocation: insidePanel) == nil)
    #expect(controller.browser.directory == previous)

    // Window-assigned side button event (e.g. delivered to NotchPanel while inactive) is also handled directly.
    let forwardWindowAssigned = WindowBoundOtherMouseEvent(
        window: panel, location: localInsideWindow, button: 4, type: .otherMouseDown
    )
    #expect(panel.filterLocalHistoryEvent(forwardWindowAssigned, mouseLocation: insidePanel) == nil)
    #expect(controller.browser.directory == next)

    // Side button while cursor is still in the notch trigger area above panel.frame also navigates.
    let screen = try #require(panel.screen ?? NSScreen.main)
    let notch = NotchGeometry(screen: screen)
    let trigger = NotchGeometry.trigger(frame: screen.frame, visibleFrame: screen.visibleFrame, notch: notch)
    let triggerPoint = NSPoint(x: trigger.midX, y: trigger.maxY - 1)
    let backInTrigger = try makeSideMouseEvent(button: 3, windowNumber: 0, location: triggerPoint)
    #expect(panel.filterLocalHistoryEvent(backInTrigger, mouseLocation: triggerPoint) == nil)
    #expect(controller.browser.directory == previous)

    // Middle click is left untouched for normal UI controls.
    let middleClick = WindowBoundOtherMouseEvent(
        window: panel, location: localInsideWindow, button: 2, type: .otherMouseDown
    )
    #expect(panel.filterLocalHistoryEvent(middleClick, mouseLocation: insidePanel) === middleClick)
    #expect(controller.browser.directory == previous)

    // Swipe over the panel navigates even when not key.
    let forwardSwipe = HistorySwipeEvent(deltaX: -1)
    #expect(panel.filterLocalHistoryEvent(forwardSwipe, mouseLocation: insidePanel) == nil)
    #expect(controller.browser.directory == next)

    // Back/forward shortcut synthesized by a mouse driver while an auxiliary window is key still navigates the hovered panel.
    let auxiliaryWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
                                   styleMask: [.titled], backing: .buffered, defer: false)
    auxiliaryWindow.isReleasedWhenClosed = false
    defer { auxiliaryWindow.close() }
    let backShortcut = PanelCommand.back.defaultShortcut
    let driverKeyEvent = try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: backShortcut.modifiers,
        timestamp: 0, windowNumber: auxiliaryWindow.windowNumber, context: nil,
        characters: "[", charactersIgnoringModifiers: "[", isARepeat: false,
        keyCode: backShortcut.keyCode
    ))
    #expect(panel.filterLocalHistoryEvent(driverKeyEvent, mouseLocation: insidePanel, activeKeyWindow: auxiliaryWindow) == nil)
    #expect(controller.browser.directory == previous)
}

@MainActor
@Test func hoverFocusesPanelWithoutClickAndRestoresPreviousAppOnExit() throws {
    let app = NSApplication.shared
    let windows = Set(app.windows.map(ObjectIdentifier.init))
    let appearance = app.appearance
    defer { app.appearance = appearance }
    let suite = "local.notchfinder.panel-hover-focus-tests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    var isCurrentActive = false
    var isMouseDown = false
    var activationCount = 0
    var restoreCount = 0

    let focusDesktop = PanelFocusDesktop(
        isCurrentAppActive: { isCurrentActive },
        frontmostApplication: {
            guard !isCurrentActive else { return nil }
            return PanelFocusDesktop.Application(
                isRunning: { true },
                activate: {
                    restoreCount += 1
                    isCurrentActive = false
                }
            )
        },
        activateCurrentApp: {
            activationCount += 1
            isCurrentActive = true
        },
        isMouseButtonDown: { isMouseDown },
        isWindowTopmost: { window, point in window.frame.contains(point) }
    )

    let settings = NotchSettings(defaults: defaults)
    settings.hoverEnabled = true
    settings.autoHide = true
    settings.hoverDelay = 0
    settings.hideDelay = 0
    settings.animation = .off
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: root.appending(path: "history.plist"))
    let controller = NotchController(settings: settings, shortcuts: PanelShortcuts(defaults: defaults),
                                     clipboardHistory: clipboard, focusDesktop: focusDesktop)
    controller.start()
    defer {
        settings.panelPinned = false
        controller.prepareToShowPreferences()
        controller.stop()
    }

    let screen = try #require(NSScreen.main)
    let notch = NotchGeometry(screen: screen)
    let trigger = NotchGeometry.trigger(frame: screen.frame, visibleFrame: screen.visibleFrame, notch: notch)
    let triggerPoint = NSPoint(x: trigger.midX, y: trigger.midY)
    let outsidePoint = NSPoint(x: screen.visibleFrame.minX + 12, y: screen.visibleFrame.minY + 12)

    // Hovering the notch opens the panel and activates immediately without clicking.
    controller.updateHover(at: triggerPoint)
    let panel = try #require(app.windows.compactMap { $0 as? NotchPanel }.first {
        !windows.contains(ObjectIdentifier($0)) && $0.title == "Notch Finder" && $0.isVisible
    })
    #expect(isCurrentActive)
    #expect(activationCount == 1)

    // Auto-hiding when cursor leaves restores focus to the previous app.
    controller.updateHover(at: outsidePoint)
    #expect(!isCurrentActive)
    #expect(restoreCount == 1)

    // Pinned panel: dragging a file into the panel does not steal focus mid-drag, then focuses on release.
    settings.panelPinned = true
    controller.showPanel(focus: false)
    controller.handleExternalApplicationActivated(at: outsidePoint)
    isCurrentActive = false
    let insidePoint = NSPoint(x: panel.frame.midX, y: panel.frame.midY)

    isMouseDown = true
    controller.updateHover(at: insidePoint)
    #expect(!isCurrentActive)

    isMouseDown = false
    controller.updateHover(at: insidePoint)
    #expect(isCurrentActive)
    #expect(activationCount == 2)

    // Leaving a pinned panel after hover-only interaction restores the previous app.
    controller.updateHover(at: outsidePoint)
    #expect(!isCurrentActive)
    #expect(restoreCount == 2)

    // Explicit click inside a pinned panel retains focus when the pointer moves outside.
    controller.updateHover(at: insidePoint)
    #expect(isCurrentActive)
    #expect(activationCount == 3)
    panel.onExplicitFocus?()
    controller.updateHover(at: outsidePoint)
    #expect(isCurrentActive)
    #expect(restoreCount == 2)

    // Switching apps (e.g. Command-Tab) while pointer sits inside the panel does not yank focus back until moved.
    controller.updateHover(at: insidePoint)
    isCurrentActive = false
    controller.handleExternalApplicationActivated(at: insidePoint)
    controller.updateHover(at: insidePoint)
    #expect(!isCurrentActive)

    controller.updateHover(at: NSPoint(x: insidePoint.x + 8, y: insidePoint.y))
    #expect(isCurrentActive)
    #expect(activationCount == 4)
}

@MainActor
@Test func screenChangeKeepsHoverOpenedPanelAutoHiding() throws {
    let app = NSApplication.shared
    let appearance = app.appearance
    defer { app.appearance = appearance }
    let suite = "local.notchfinder.panel-screen-change-tests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let focusDesktop = PanelFocusDesktop(
        isCurrentAppActive: { true },
        frontmostApplication: { nil },
        activateCurrentApp: {},
        isMouseButtonDown: { false },
        isWindowTopmost: { window, point in window.frame.contains(point) }
    )
    let settings = NotchSettings(defaults: defaults)
    settings.hoverEnabled = true
    settings.autoHide = true
    settings.hoverDelay = 0
    settings.hideDelay = 0
    settings.animation = .off
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: root.appending(path: "history.plist"))
    let controller = NotchController(settings: settings, shortcuts: PanelShortcuts(defaults: defaults),
                                     clipboardHistory: clipboard, focusDesktop: focusDesktop)
    controller.start()
    defer {
        controller.prepareToShowPreferences()
        controller.stop()
    }

    let screen = try #require(NSScreen.main)
    let notch = NotchGeometry(screen: screen)
    let trigger = NotchGeometry.trigger(frame: screen.frame, visibleFrame: screen.visibleFrame, notch: notch)
    let outsidePoint = NSPoint(x: screen.visibleFrame.minX + 12, y: screen.visibleFrame.minY + 12)

    controller.updateHover(at: NSPoint(x: trigger.midX, y: trigger.midY))
    #expect(controller.isPanelVisible)

    // A Dock or resolution change must not turn the hover session into a manual one that waits for the pointer.
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: app)
    #expect(controller.isPanelVisible)
    controller.updateHover(at: outsidePoint)
    #expect(!controller.isPanelVisible)
}

@Test func screenChangeKeepsPanelOnItsDisplay() {
    // The panel stays on its own display, even when the pointer is on another one.
    #expect(NotchController.displayIndex(keeping: 7, among: [3, 7], pointerIndex: 0) == 1)
    // When that display is gone, the panel follows the pointer, then falls back to the first display.
    #expect(NotchController.displayIndex(keeping: 7, among: [3, 5], pointerIndex: 1) == 1)
    #expect(NotchController.displayIndex(keeping: 7, among: [3, 5], pointerIndex: nil) == 0)
    #expect(NotchController.displayIndex(keeping: nil, among: [3], pointerIndex: nil) == 0)
    #expect(NotchController.displayIndex(keeping: 7, among: [], pointerIndex: nil) == nil)
}

@MainActor
@Test func backNavigationCanonicalizesFoldersAndSkipsRemovedOrDuplicateHistory() async throws {
    let suite = "local.notchfinder.history-canonical-tests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }

    func createFolder(_ name: String) throws -> URL {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    let home = try createFolder("Home")
    let desktop = try createFolder("Desktop")
    let temp = try createFolder("Temp")
    let homeLink = root.appending(path: "HomeLink")
    try manager.createSymbolicLink(at: homeLink, withDestinationURL: home)

    // 1. Canonical Destination equality/hashing prevents duplicate self-entries in backHistory.
    let homeAsFile = URL(fileURLWithPath: home.path, isDirectory: false)
    let homeAsDir = URL(fileURLWithPath: home.path, isDirectory: true)
    let homeWithDotDot = home.appending(path: "../Home", directoryHint: .isDirectory)
    let destinations: Set<FileBrowser.Destination> = [
        .folder(homeAsFile),
        .folder(homeAsDir),
        .folder(homeWithDotDot)
    ]
    #expect(destinations.count == 1)

    let settings = NotchSettings(defaults: defaults)
    let sidebar = SidebarLocations(defaults: defaults)
    let browser = FileBrowser(initialDirectory: homeAsFile, sidebar: sidebar, settings: settings)
    browser.navigate(to: homeAsDir)
    browser.navigate(to: homeWithDotDot)
    #expect(!browser.canGoBack)

    let linkAsFile = URL(fileURLWithPath: homeLink.path, isDirectory: false)
    let linkAsDir = URL(fileURLWithPath: homeLink.path, isDirectory: true)
    browser.navigate(to: linkAsFile)
    browser.navigate(to: linkAsDir)
    #expect(browser.canGoBack)
    browser.goBack()
    #expect(browser.directory == FileBrowser.canonicalFolderURL(home))
    #expect(!browser.canGoBack)

    // 2. Deleted middle folders and resulting adjacent/self duplicates are skipped on Back and Forward.
    browser.navigate(to: desktop)
    browser.navigate(to: temp)
    browser.navigate(to: desktop)
    try manager.removeItem(at: temp)
    browser.goBack()
    #expect(browser.directory == FileBrowser.canonicalFolderURL(home))
    browser.goForward()
    #expect(browser.directory == FileBrowser.canonicalFolderURL(desktop))

    // 3. Unmounting a volume removes its history and strips trailing self-entries.
    let externalRoot = try createFolder("ExternalVolume")
    let externalSub = externalRoot.appending(path: "Media", directoryHint: .isDirectory)
    try manager.createDirectory(at: externalSub, withIntermediateDirectories: false)
    let mounted = FileBrowser(initialDirectory: home, sidebar: sidebar, settings: settings)
    mounted.navigate(to: externalSub)
    mounted.navigate(to: home)
    mounted.volumeDidUnmount(at: externalRoot)
    #expect(mounted.directory == FileBrowser.canonicalFolderURL(home))
    #expect(!mounted.canGoBack)

    // 4. Tag rename updates history and tag deletion removes dead entries + compacts duplicates.
    _ = try sidebar.upsertTag(named: "OldTag", color: .blue)
    let noSpotlightSource = BrowserContentRefresh.Source(
        read: { destination, includeHidden in
            if case .folder(let folder) = destination {
                return try await FileBrowser.readContents(of: folder, includeHidden: includeHidden)
            }
            return []
        },
        searchUpdates: { _, _ in AsyncThrowingStream { $0.finish() } }
    )
    let tagBrowser = FileBrowser(initialDirectory: home, sidebar: sidebar, settings: settings, contentSource: noSpotlightSource)
    tagBrowser.showTag("OldTag")
    tagBrowser.navigate(to: desktop)
    tagBrowser.beginEditing(.renameTag("OldTag"))
    tagBrowser.editText = "NewTag"
    tagBrowser.commitEditing()
    try await waitUntil { !tagBrowser.isUpdatingFiles }
    tagBrowser.goBack()
    #expect(tagBrowser.destination == .tag("NewTag"))

    let deletedTagBrowser = FileBrowser(initialDirectory: home, sidebar: sidebar, settings: settings, contentSource: noSpotlightSource)
    deletedTagBrowser.showTag("NewTag")
    deletedTagBrowser.navigate(to: desktop)
    deletedTagBrowser.showTag("NewTag")
    deletedTagBrowser.deleteSidebarTag("NewTag")
    try await waitUntil { !deletedTagBrowser.isUpdatingFiles }
    #expect(deletedTagBrowser.destination == .folder(desktop))
    deletedTagBrowser.goBack()
    #expect(deletedTagBrowser.destination == .folder(home))
}

@Test func swipeTracksOneGestureAcrossRespondersAndRejectsStaleCompletions() throws {
    let host = TestHistorySwipeHost()
    let swipe = PanelHistorySwipe(host: host)
    func dispatch(_ event: NSEvent) -> Bool {
        var passed = false
        swipe.dispatch(event) { passed = true }
        return passed
    }
    host.target = .scrollable
    #expect(dispatch(HistoryScrollEvent(dx: 15)))
    #expect(host.updates.isEmpty)

    host.target = .none
    #expect(dispatch(HistoryScrollEvent(dx: 1, dy: 1)))
    #expect(!dispatch(HistoryScrollEvent(dx: 8, phase: .changed)))
    #expect(host.scrollCancellations == 1)
    let previous = try #require(host.updates.first)
    host.tab = UUID()
    #expect(previous(0.8, .ended, true))
    #expect(host.navigations.isEmpty)

    host.target = .deferred
    let deferred = HistoryScrollEvent(dx: -15)
    swipe.dispatch(deferred) {
        #expect(swipe.handleResponderEvent(deferred))
        #expect(swipe.handleResponderEvent(deferred))
    }
    #expect(host.updates.count == 2)
    #expect(previous(1, .ended, true))
    let current = try #require(host.updates.last)
    #expect(current(-0.3, .ended, false))
    #expect(current(-1, [], true))
    #expect(host.navigations == [true])
    #expect(!dispatch(HistoryScrollEvent(dx: -5, phase: [], momentumPhase: .changed)))
    #expect(!dispatch(HistoryScrollEvent(dx: 0, phase: [], momentumPhase: .ended)))
    #expect(dispatch(HistoryScrollEvent(dx: -5, phase: [], momentumPhase: .changed)))

    // An old native callback can arrive after hiding and reopening on the same tab.
    host.target = .none
    #expect(!dispatch(HistoryScrollEvent(dx: 8)))
    let interrupted = try #require(host.updates.last)
    swipe.reset()
    #expect(!dispatch(HistoryScrollEvent(dx: 8)))
    #expect(interrupted(1, .ended, true))
    #expect(host.navigations == [true])
    let reopened = try #require(host.updates.last)
    #expect(reopened(1, .ended, true))
    #expect(host.navigations == [true, false])
}

@Test func trackpadScrollSwipeCommitsImmediatelySuppressesMomentumAndHandlesSubtleStarts() throws {
    let app = NSApplication.shared
    let windows = Set(app.windows.map(ObjectIdentifier.init))
    let appearance = app.appearance
    defer { app.appearance = appearance }
    let suite = "local.notchfinder.panel-swipe-speed-tests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appendingPathComponent("First", isDirectory: true).standardizedFileURL
    let previous = root.appendingPathComponent("Previous", isDirectory: true).standardizedFileURL
    let next = root.appendingPathComponent("Next", isDirectory: true).standardizedFileURL
    for folder in [first, previous, next] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    let settings = NotchSettings(defaults: defaults)
    settings.hoverEnabled = false
    settings.autoHide = false
    settings.animation = .off
    settings.startupFolder = .custom
    settings.customFolder = first.path
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: root.appending(path: "history.plist"))
    let controller = NotchController(settings: settings, shortcuts: PanelShortcuts(defaults: defaults), clipboardHistory: clipboard)
    controller.start()
    controller.showPanel(focus: true)
    let panel = try #require(app.windows.compactMap { $0 as? NotchPanel }.first {
        !windows.contains(ObjectIdentifier($0)) && $0.title == "Notch Finder" && $0.isVisible
    })
    defer {
        controller.prepareToShowPreferences()
        controller.stop()
        panel.orderOut(nil)
    }

    controller.tabs.navigate(to: previous)
    controller.tabs.navigate(to: next)
    try #require(controller.browser.directory == next)

    let swipingEnabled = NSEvent.isSwipeTrackingFromScrollEventsEnabled
    let listPoint = NSPoint(x: panel.frame.width * 0.65, y: panel.frame.height * 0.5)

    // 1. Committed swipe navigates on phase == .ended (before isComplete), and a second swipe starts immediately.
    let swipe1 = HistoryScrollEvent(dx: 20, window: panel, location: listPoint, steps: [
        (0.3, .ended, false),
        (0.7, [], false),
        (1.0, [], true)
    ])
    panel.sendEvent(swipe1)
    #expect(controller.browser.directory == (swipingEnabled ? previous : next))
    if swipingEnabled {
        #expect(swipe1.deliveredSteps == 1)
        #expect(swipe1.didStop)
    }

    // Leftover momentum from swipe1 does not navigate, while a new physical touch immediately clears suppression.
    let momentumChanged = HistoryScrollEvent(dx: 18, phase: [], momentumPhase: .changed, window: panel, location: listPoint)
    panel.sendEvent(momentumChanged)
    #expect(!momentumChanged.trackedSwipe)
    #expect(controller.browser.directory == (swipingEnabled ? previous : next))

    let swipe2 = HistoryScrollEvent(dx: 20, window: panel, location: listPoint, steps: [
        (0.3, .ended, false),
        (0.7, [], false),
        (1.0, [], true)
    ])
    panel.sendEvent(swipe2)
    #expect(controller.browser.directory == (swipingEnabled ? first : next))
    if swipingEnabled {
        #expect(swipe2.deliveredSteps == 1)
        #expect(swipe2.didStop)
    }

    // Momentum end clears cleanly and discrete wheel events pass through without navigating.
    let momentumEnded = HistoryScrollEvent(dx: 0, phase: [], momentumPhase: .ended, window: panel, location: listPoint)
    panel.sendEvent(momentumEnded)
    #expect(!momentumEnded.trackedSwipe)
    let discreteWheel = HistoryScrollEvent(dx: 20, phase: [], momentumPhase: [], window: panel, location: listPoint)
    panel.sendEvent(discreteWheel)
    #expect(!discreteWheel.trackedSwipe)

    // 2. Gentle / slightly diagonal starts accumulate across mayBegin -> began -> changed.
    controller.tabs.goForward()
    controller.tabs.goForward()
    try #require(controller.browser.directory == next)
    let mayBegin = HistoryScrollEvent(dx: 0, dy: 0, phase: .mayBegin, window: panel, location: listPoint)
    let gentleBegan = HistoryScrollEvent(dx: 1, dy: -2, phase: .began, window: panel, location: listPoint)
    let followChanged = HistoryScrollEvent(dx: 15, dy: 0, phase: .changed, window: panel, location: listPoint, steps: [
        (0.35, .ended, false),
        (1.0, [], true)
    ])
    panel.sendEvent(mayBegin)
    panel.sendEvent(gentleBegan)
    panel.sendEvent(followChanged)
    #expect(!mayBegin.trackedSwipe && !gentleBegan.trackedSwipe)
    #expect(followChanged.trackedSwipe == swipingEnabled)
    #expect(controller.browser.directory == (swipingEnabled ? previous : next))
    if swipingEnabled {
        #expect(followChanged.deliveredSteps == 1)
        #expect(followChanged.didStop)
    }

    // 3. Gradual vertical scroll that drifts horizontally locks to vertical and does not trigger navigation.
    let verticalBegan = HistoryScrollEvent(dx: 0, dy: 3, phase: .began, window: panel, location: listPoint)
    let verticalLocked = HistoryScrollEvent(dx: 0, dy: 4, phase: .changed, window: panel, location: listPoint)
    let horizontalDrift = HistoryScrollEvent(dx: 20, dy: 0, phase: .changed, window: panel, location: listPoint)
    let verticalEnded = HistoryScrollEvent(dx: 0, dy: 0, phase: .ended, window: panel, location: listPoint)
    for event in [verticalBegan, verticalLocked, horizontalDrift, verticalEnded] {
        panel.sendEvent(event)
        #expect(!event.trackedSwipe)
    }
    #expect(controller.browser.directory == (swipingEnabled ? previous : next))

    // 4. Scroll views absorbing .began and forwarding .changed directly to scrollWheel(with:) still navigate.
    let forwardedChanged = HistoryScrollEvent(dx: 20, phase: .changed, steps: [
        (0.3, .ended, false),
        (1.0, [], true)
    ])
    panel.scrollWheel(with: forwardedChanged)
    #expect(forwardedChanged.trackedSwipe == swipingEnabled)
    #expect(controller.browser.directory == (swipingEnabled ? first : next))
}

@Test func scrollSwipeRespectsHorizontalScrollViewEdgesAndSuppressesMomentum() async throws {
    let app = NSApplication.shared
    let windows = Set(app.windows.map(ObjectIdentifier.init))
    let appearance = app.appearance
    defer { app.appearance = appearance }
    let suite = "local.notchfinder.panel-horizontal-edge-tests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appendingPathComponent("First", isDirectory: true).standardizedFileURL
    let previous = root.appendingPathComponent("Previous", isDirectory: true).standardizedFileURL
    let next = root.appendingPathComponent("Next", isDirectory: true).standardizedFileURL
    for folder in [first, previous, next] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let colA = previous.appendingPathComponent("ColA", isDirectory: true)
    let colB = colA.appendingPathComponent("ColB", isDirectory: true)
    let colC = colB.appendingPathComponent("ColC", isDirectory: true)
    try FileManager.default.createDirectory(at: colC, withIntermediateDirectories: true)
    try Data().write(to: colC.appendingPathComponent("Leaf.txt"))

    let settings = NotchSettings(defaults: defaults)
    settings.hoverEnabled = false
    settings.autoHide = false
    settings.animation = .off
    settings.defaultDisplayMode = .columns
    settings.startupFolder = .custom
    settings.customFolder = first.path
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: root.appending(path: "history.plist"))
    let controller = NotchController(settings: settings, shortcuts: PanelShortcuts(defaults: defaults), clipboardHistory: clipboard)
    controller.start()
    controller.showPanel(focus: true)
    let panel = try #require(app.windows.compactMap { $0 as? NotchPanel }.first {
        !windows.contains(ObjectIdentifier($0)) && $0.title == "Notch Finder" && $0.isVisible
    })
    defer {
        controller.prepareToShowPreferences()
        controller.stop()
        panel.orderOut(nil)
    }

    controller.tabs.navigate(to: previous)
    controller.tabs.navigate(to: next)
    controller.tabs.goBack()
    try #require(controller.browser.directory == previous)
    try #require(controller.browser.displayMode == .columns)

    let browser = controller.browser
    func findHorizontalScrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let scrollView = view as? NSScrollView,
           let documentView = scrollView.documentView,
           scrollView.documentVisibleRect.width > 0,
           documentView.bounds.width > scrollView.documentVisibleRect.width + 20 {
            return scrollView
        }
        for subview in view.subviews {
            if let match = findHorizontalScrollView(in: subview) { return match }
        }
        return nil
    }

    func prepareColumnScrollView() async throws -> (scrollView: NSScrollView, minX: CGFloat, maxX: CGFloat, center: NSPoint) {
        try await waitUntil { browser.entries.contains { $0.url.lastPathComponent == "ColA" } }
        let colAID = try #require(browser.entries.first { $0.url.lastPathComponent == "ColA" }).id
        browser.selectColumnItems([colAID], in: nil)
        try await waitUntil { browser.listing.entries(in: colAID).contains { $0.url.lastPathComponent == "ColB" } }
        let colBID = try #require(browser.listing.entries(in: colAID).first { $0.url.lastPathComponent == "ColB" }).id
        browser.selectColumnItems([colBID], in: colAID)
        try await waitUntil { browser.listing.entries(in: colBID).contains { $0.url.lastPathComponent == "ColC" } }
        let colCID = try #require(browser.listing.entries(in: colBID).first { $0.url.lastPathComponent == "ColC" }).id
        browser.selectColumnItems([colCID], in: colBID)
        try await waitUntil { browser.listing.entries(in: colCID).contains { $0.url.lastPathComponent == "Leaf.txt" } }
        try await waitUntil { findHorizontalScrollView(in: panel.contentView) != nil }

        let scrollView = try #require(findHorizontalScrollView(in: panel.contentView))
        let documentBounds = try #require(scrollView.documentView?.bounds)
        let insets = scrollView.contentInsets
        let minX = documentBounds.minX - insets.left
        let maxX = documentBounds.maxX + insets.right - scrollView.documentVisibleRect.width
        try #require(maxX - minX > 20)
        let center = scrollView.convert(NSPoint(x: scrollView.bounds.midX, y: scrollView.bounds.midY), to: nil)
        return (scrollView, minX, maxX, center)
    }

    let initial = try await prepareColumnScrollView()
    let swipingEnabled = NSEvent.isSwipeTrackingFromScrollEventsEnabled

    // In the middle of horizontal content, neither Back nor Forward starts swipe tracking.
    initial.scrollView.contentView.scroll(to: NSPoint(x: (initial.minX + initial.maxX) / 2, y: initial.scrollView.documentVisibleRect.minY))
    initial.scrollView.reflectScrolledClipView(initial.scrollView.contentView)
    let midBack = HistoryScrollEvent(dx: 20, window: panel, location: initial.center)
    panel.sendEvent(midBack)
    #expect(!midBack.trackedSwipe)
    #expect(controller.browser.directory == previous)
    let midForward = HistoryScrollEvent(dx: -20, window: panel, location: initial.center)
    panel.sendEvent(midForward)
    #expect(!midForward.trackedSwipe)
    #expect(controller.browser.directory == previous)

    // At the left edge, Forward still scrolls content right, whereas Back navigates to first.
    initial.scrollView.contentView.scroll(to: NSPoint(x: initial.minX, y: initial.scrollView.documentVisibleRect.minY))
    initial.scrollView.reflectScrolledClipView(initial.scrollView.contentView)
    let leftForward = HistoryScrollEvent(dx: -20, window: panel, location: initial.center)
    panel.sendEvent(leftForward)
    #expect(!leftForward.trackedSwipe)
    #expect(controller.browser.directory == previous)

    let leftBack = HistoryScrollEvent(dx: 20, window: panel, location: initial.center, steps: [
        (0.3, .ended, false),
        (1.0, [], true)
    ])
    panel.sendEvent(leftBack)
    #expect(leftBack.trackedSwipe == swipingEnabled)
    #expect(controller.browser.directory == (swipingEnabled ? first : previous))

    // Leftover horizontal momentum right after a committed swipe is consumed before reaching subviews.
    let leftoverMomentum = HistoryScrollEvent(dx: -25, phase: [], momentumPhase: .changed, window: panel, location: initial.center)
    panel.sendEvent(leftoverMomentum)
    #expect(!leftoverMomentum.trackedSwipe)
    #expect(abs(initial.scrollView.documentVisibleRect.origin.x - initial.minX) <= 1 || !swipingEnabled)

    if swipingEnabled {
        controller.tabs.goForward()
        try #require(controller.browser.directory == previous)
        let reloaded = try await prepareColumnScrollView()

        // At the right edge, Back still scrolls content left, whereas Forward navigates to next.
        reloaded.scrollView.contentView.scroll(to: NSPoint(x: reloaded.maxX, y: reloaded.scrollView.documentVisibleRect.minY))
        reloaded.scrollView.reflectScrolledClipView(reloaded.scrollView.contentView)
        let rightBack = HistoryScrollEvent(dx: 20, window: panel, location: reloaded.center)
        panel.sendEvent(rightBack)
        #expect(!rightBack.trackedSwipe)
        #expect(controller.browser.directory == previous)

        let rightForward = HistoryScrollEvent(dx: -20, window: panel, location: reloaded.center, steps: [
            (-0.3, .ended, false),
            (-1.0, [], true)
        ])
        panel.sendEvent(rightForward)
        #expect(rightForward.trackedSwipe)
        #expect(controller.browser.directory == next)
    }
}

private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(condition(), sourceLocation: sourceLocation)
}
}

private final class WindowBoundOtherMouseEvent: NSEvent {
    private let boundWindow: NSWindow
    private let boundWindowNumber: Int
    private let localPoint: NSPoint
    private let button: Int
    private let mouseType: NSEvent.EventType

    @MainActor
    init(window: NSWindow, location: NSPoint, button: Int, type: NSEvent.EventType) {
        boundWindow = window
        boundWindowNumber = window.windowNumber
        localPoint = location
        self.button = button
        mouseType = type
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var type: NSEvent.EventType { mouseType }
    override var buttonNumber: Int { button }
    override var window: NSWindow? { boundWindow }
    override var windowNumber: Int { boundWindowNumber }
    override var locationInWindow: NSPoint { localPoint }
}

@MainActor
private final class TestHistorySwipeHost: HistorySwipeHost {
    var tab = UUID()
    var target: PanelHistorySwipe.HorizontalScrollTarget = .none
    var scrollCancellations = 0
    var navigations: [Bool] = []
    var updates: [(CGFloat, NSEvent.Phase, Bool) -> Bool] = []
    var swipeNavigation: PanelHistorySwipe.Navigation? {
        .init(tab: tab, destination: .recentItems, clipboard: false, canGoBack: true, canGoForward: true)
    }
    func horizontalScrollTarget(at point: NSPoint, forward: Bool) -> PanelHistorySwipe.HorizontalScrollTarget { target }
    func cancelPendingScroll(matching event: NSEvent) { scrollCancellations += 1 }
    func trackHistorySwipe(_ event: NSEvent, navigation: PanelHistorySwipe.Navigation,
                           update: @escaping (CGFloat, NSEvent.Phase, Bool) -> Bool) { updates.append(update) }
    func navigateBySwipe(forward: Bool) { navigations.append(forward) }
}

private final class HistoryScrollEvent: NSEvent {
    private let dx: CGFloat
    private let dy: CGFloat
    private let scrollPhase: NSEvent.Phase
    private let scrollMomentumPhase: NSEvent.Phase
    private let boundWindow: NSWindow?
    private let boundWindowNumber: Int
    private let localPoint: NSPoint
    private let steps: [(amount: CGFloat, phase: NSEvent.Phase, complete: Bool)]
    private(set) var deliveredSteps = 0
    private(set) var didStop = false
    private(set) var trackedSwipe = false

    @MainActor
    init(dx: CGFloat, dy: CGFloat = 0, phase: NSEvent.Phase = .began,
         momentumPhase: NSEvent.Phase = [], outcome: NSEvent.Phase = .ended,
         window: NSWindow? = nil, location: NSPoint = .zero,
         steps: [(amount: CGFloat, phase: NSEvent.Phase, complete: Bool)]? = nil) {
        self.dx = dx
        self.dy = dy
        self.scrollPhase = phase
        self.scrollMomentumPhase = momentumPhase
        self.boundWindow = window
        self.boundWindowNumber = window?.windowNumber ?? 0
        self.localPoint = location
        self.steps = steps ?? [(dx.sign == .minus ? -1 : 1, outcome, true)]
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var type: NSEvent.EventType { .scrollWheel }
    override var window: NSWindow? { boundWindow }
    override var windowNumber: Int { boundWindowNumber }
    override var locationInWindow: NSPoint { localPoint }
    override var cgEvent: CGEvent? { nil }
    override var hasPreciseScrollingDeltas: Bool { true }
    override var scrollingDeltaX: CGFloat { dx }
    override var scrollingDeltaY: CGFloat { dy }
    override var phase: NSEvent.Phase { scrollPhase }
    override var momentumPhase: NSEvent.Phase { scrollMomentumPhase }

    override func trackSwipeEvent(
        options: NSEvent.SwipeTrackingOptions, dampenAmountThresholdMin: CGFloat, max: CGFloat,
        usingHandler handler: @escaping (CGFloat, NSEvent.Phase, Bool, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {
        trackedSwipe = true
        var stop: ObjCBool = false
        for step in steps where !stop.boolValue {
            deliveredSteps += 1
            handler(step.amount, step.phase, step.complete, &stop)
        }
        didStop = stop.boolValue
    }
}

private final class HistorySwipeEvent: NSEvent {
    private let horizontalDelta: CGFloat
    private let boundWindow: NSWindow?
    private let boundWindowNumber: Int

    @MainActor
    init(deltaX: CGFloat, window: NSWindow? = nil) {
        horizontalDelta = deltaX
        boundWindow = window
        boundWindowNumber = window?.windowNumber ?? 0
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var type: NSEvent.EventType { .swipe }
    override var deltaX: CGFloat { horizontalDelta }
    override var window: NSWindow? { boundWindow }
    override var windowNumber: Int { boundWindowNumber }
}
