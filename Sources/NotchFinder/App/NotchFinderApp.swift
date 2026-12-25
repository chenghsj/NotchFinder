import AppKit

@main
@MainActor
enum NotchFinderApp {
    static func main() {
        if CommandLine.arguments.dropFirst().first == AppUninstaller.helperArgument {
            AppUninstaller.finishAfterQuit()
            return
        }
        if CommandLine.arguments.dropFirst().first == AgentCLI.argument {
            exit(AgentCLI.run(Array(CommandLine.arguments.dropFirst(2))))
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    enum StartupWindow {
        case panel, preferences
    }

    // A non-nil request is presented once the permission check and controller startup finish.
    private(set) var pendingStartupWindow: StartupWindow? = .panel
    private let settings = NotchSettings()
    private let shortcuts = PanelShortcuts()
    private lazy var controller = NotchController(settings: settings, shortcuts: shortcuts)
    private lazy var updates = AppUpdates(settings: settings)
    private lazy var preferences = PreferencesWindowController(settings: settings, shortcuts: shortcuts,
                                                              controller: controller, updates: updates,
                                                              uninstall: { [unowned self] in try self.uninstall() })
    private var dockIconVisibility: DockIconVisibility?
    private let installedBundle = try? AppUninstaller.bundleIdentity(at: Bundle.main.bundleURL)
    private var pendingUninstall: AppUninstaller.Session?
    private var globalHotKeys: PanelGlobalHotKeys?
    private var agentServer: AgentServer?
    private lazy var agentConsent = AgentConsent(settings: settings)
    private var settingsMenuItems: [NSMenuItem] = []
    private var localizedMenuItems: [(item: NSMenuItem, key: String)] = []
    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu()

    func applicationDidFinishLaunching(_ notification: Notification) {
        L10n.select(settings.interfaceLanguage)
        settings.interfaceLanguageDidChange = { [weak self] language in
            L10n.select(language)
            self?.updateLanguage()
        }
        configureAppMenu()
        dockIconVisibility = DockIconVisibility(
            settings: settings,
            application: NSApp,
            isPreferencesVisible: { [weak self] in
                guard let self, pendingStartupWindow == nil else { return false }
                return preferences.isVisible
            }
        )

        let opensPreferences = ProcessInfo.processInfo.arguments.contains("--settings")
        if opensPreferences { pendingStartupWindow = .preferences }
        let opensFolder = !opensPreferences && !settings.opensClipboardAtStartup && settings.startSearch == nil
        let startupDirectory = opensFolder ? (settings.startDirectory ?? FileManager.default.homeDirectoryForCurrentUser) : nil
        Task { [weak self] in
            let needsPermission = await Task.detached(priority: .userInitiated) {
                FileAccess.needsStartupPermission(for: startupDirectory)
            }.value
            self?.finishLaunching(needsPermission: needsPermission)
        }
    }

    private func finishLaunching(needsPermission: Bool) {
        let opensFileAccessSettings = needsPermission && FileAccess.confirmRequest()
        if opensFileAccessSettings { FileAccess.openSystemSettings() }

        // Creating the browser loads sidebar locations and mounted volumes.
        controller.openSettings = { [weak self] in self?.openPreferences() }
        preferences.onWindowDidLeaveForeground = { [weak self] in
            self?.dockIconVisibility?.flushPendingAccessoryHide()
        }

        // macOS remembers menu bar apps even after their temporary bundles are deleted.
        if ProcessInfo.processInfo.environment["NOTCH_FINDER_TEST_DATA_DIR"] == nil {
            configureStatusItem()
        }

        let globalHotKeys = PanelGlobalHotKeys { [weak self] command in
            guard let self else { return }
            if self.preferences.isRecording {
                self.shortcuts.capture(self.shortcuts[command])
                return
            }
            switch command {
            case .togglePanel: self.controller.togglePanel()
            case .openClipboard: self.controller.toggleClipboard()
            default: break
            }
        }
        self.globalHotKeys = globalHotKeys
        shortcuts.installGlobals = { [weak globalHotKeys] in globalHotKeys?.update($0) == true }
        shortcuts.settingsShortcutChanged = { [weak self] in self?.updatePreferencesKey($0) }
        shortcuts.installInitialGlobals()
        updatePreferencesKey(shortcuts[.settings])

        controller.start()
        let requestedWindow = pendingStartupWindow
        pendingStartupWindow = nil
        if !opensFileAccessSettings, let requestedWindow {
            switch requestedWindow {
            case .panel: controller.showPanel()
            case .preferences: openPreferences()
            }
        }

        settings.updatePreferencesDidChange = { [weak self] in self?.updates.restart() }
        updates.restart()

        settings.agentAccessDidChange = { [weak self] in self?.updateAgentServer() }
        updateAgentServer()
    }

    private func updateAgentServer() {
        agentServer?.stop()
        agentServer = nil
        settings.agentAccessError = nil
        guard settings.allowsAgentAccess else { return }
        let commands = AgentCommands(controller: controller, settings: settings)
        do {
            let server = AgentServer(url: try AgentSocket.defaultURL()) { [agentConsent] request in
                guard await agentConsent.isGranted() else {
                    return AgentResponse.failure("The user did not allow agent control. Do not retry unless they ask you to").encoded()
                }
                return await commands.respond(to: request)
            }
            try server.start()
            agentServer = server
        } catch {
            settings.agentAccessError = error.localizedDescription
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Startup already owes the user a window. Coalesce additional opens with that request.
        guard pendingStartupWindow == nil else { return false }
        if preferences.isVisible { openPreferences() }
        else { controller.showPanel() }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard pendingStartupWindow == nil else { return .terminateNow }
        func replyWhenReady() {
            let decision = applicationShouldTerminate(sender)
            if decision == .terminateNow {
                sender.reply(toApplicationShouldTerminate: true)
            } else if decision == .terminateCancel {
                pendingUninstall?.cancel()
                pendingUninstall = nil
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        if controller.browser.fileHistory.deferQuitIfRunning(replyWhenReady) {
            return .terminateLater
        }
        if updates.deferQuitForUpdateCancellation(replyWhenReady) {
            return .terminateLater
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard pendingStartupWindow == nil else { return }
        agentServer?.stop()
        updates.stop()
        controller.stop()
        controller.clipboardHistory.finishSaving()
        globalHotKeys?.stop()
        // The helper reads this confirmation and waits for EOF when our process exits.
        pendingUninstall?.confirm()
    }

    private func uninstall() throws {
        guard pendingUninstall == nil else { return }
        guard !controller.browser.isUpdatingFiles, !updates.manualCheckUnavailable else {
            throw AppUninstaller.Failure(L10n.text("請等候檔案操作或更新完成，或取消更新後再解除安裝。"))
        }
        pendingUninstall = try AppUninstaller.prepare(installedBundle: installedBundle, language: settings.interfaceLanguage)
        updates.stopForUninstall()
        NSApp.terminate(nil)
    }

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = makeStatusBarIcon()
        item.button?.toolTip = "Notch Finder"
        item.button?.target = self
        item.button?.action = #selector(handleStatusClick(_:))

        let showItem = addLocalizedItem("顯示檔案面板", to: statusMenu, action: #selector(showPanel))
        showItem.target = self
        let preferencesItem = addPreferencesItem(to: statusMenu)
        preferencesItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        preferencesItem.image?.isTemplate = true
        statusMenu.addItem(.separator())
        addAboutAndUpdateItems(to: statusMenu)
        statusMenu.addItem(.separator())
        addLocalizedItem("結束 Notch Finder", to: statusMenu, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem = item
    }

    private func configureAppMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Notch Finder")
        addAboutAndUpdateItems(to: appMenu)
        appMenu.addItem(.separator())
        addPreferencesItem(to: appMenu)
        appMenu.addItem(.separator())
        addLocalizedItem("結束 Notch Finder", to: appMenu, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        NSApp.mainMenu = main
    }

    private func addAboutAndUpdateItems(to menu: NSMenu) {
        addLocalizedItem("關於 Notch Finder", to: menu, action: #selector(showAbout)).target = self
        addLocalizedItem("檢查更新…", to: menu, action: #selector(checkForUpdates)).target = self
    }

    @discardableResult
    private func addPreferencesItem(to menu: NSMenu) -> NSMenuItem {
        let item = addLocalizedItem("設定…", to: menu, action: #selector(openPreferences))
        item.target = self
        settingsMenuItems.append(item)
        return item
    }

    @discardableResult
    private func addLocalizedItem(_ key: String, to menu: NSMenu, action: Selector, keyEquivalent: String = "") -> NSMenuItem {
        let item = menu.addItem(withTitle: L10n.text(key), action: action, keyEquivalent: keyEquivalent)
        localizedMenuItems.append((item, key))
        return item
    }

    private func updateLanguage() {
        for (item, key) in localizedMenuItems {
            item.title = L10n.text(key)
        }
        preferences.updateTitle()
    }

    private func updatePreferencesKey(_ key: KeyShortcut) {
        for item in settingsMenuItems {
            item.keyEquivalent = key.characters
            item.keyEquivalentModifierMask = key.modifiers
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(checkForUpdates) else { return true }
        guard pendingStartupWindow == nil else { return false }
        menuItem.title = updates.manualCheckTitle
        return !updates.manualCheckUnavailable
    }

    @objc private func handleStatusClick(_ button: NSStatusBarButton) {
        if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            openPreferences()
            return
        }

        let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
        button.highlight(true)
        defer { button.highlight(false) }
        statusMenu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: bottom), in: button)
    }

    @objc func openPreferences() {
        if pendingStartupWindow != nil {
            pendingStartupWindow = .preferences
            return
        }
        preferences.show()
    }

    @objc private func checkForUpdates() {
        updates.checkManually()
    }

    @objc private func showAbout() {
        settings.preferencesPage = .about
        openPreferences()
    }

    @objc private func showPanel() {
        controller.showPanel(focus: true)
    }
}
