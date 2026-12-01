import AppKit
import Foundation
import Testing
@testable import NotchFinder

@Suite(.serialized)
@MainActor
struct DockIconVisibilityTests {
    @Test func reopenDuringStartupPreservesTheRequestedWindow() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        #expect(!delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false))
        #expect(delegate.pendingStartupWindow == .panel)
        delegate.openPreferences()
        #expect(!delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false))
        #expect(delegate.pendingStartupWindow == .preferences)
        #expect(delegate.applicationShouldTerminate(app) == .terminateNow)
    }

    @Test func dockIconVisibilityDefersHidingUntilClosingOrLeavingPreferences() throws {
        let suiteName = "local.notchfinder.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults)
        let center = NotificationCenter()
        let sender = NSObject()
        @MainActor
        final class PolicyState {
            var policy: NSApplication.ActivationPolicy = .accessory
            var policyChanges: [NSApplication.ActivationPolicy] = []
            var appActive = true
            var prefsVisible = true
        }
        let state = PolicyState()

        let dockVisibility = DockIconVisibility(
            settings: settings,
            environment: .init(
                currentPolicy: { state.policy },
                setPolicy: { next in
                    state.policy = next
                    state.policyChanges.append(next)
                    return true
                },
                isApplicationActive: { state.appActive },
                isPreferencesVisible: { state.prefsVisible },
                notificationCenter: center,
                notificationObject: sender
            )
        )

        // 1. Turning ON applies .regular immediately.
        settings.showsDockIcon = true
        #expect(state.policy == .regular)
        #expect(state.policyChanges == [.regular])
        #expect(!dockVisibility.hasPendingAccessoryHide)

        // 2. Turning OFF while Settings is active defers .accessory and saves preference immediately.
        settings.showsDockIcon = false
        #expect(!defaults.bool(forKey: "showsDockIcon"))
        #expect(state.policy == .regular)
        #expect(dockVisibility.hasPendingAccessoryHide)

        // 3. Re-enabling before leaving Settings cancels the pending hide without extra policy churn.
        settings.showsDockIcon = true
        #expect(!dockVisibility.hasPendingAccessoryHide)
        #expect(state.policy == .regular)
        #expect(state.policyChanges == [.regular])

        // 4. Turning OFF and leaving the app (didResignActive) hides the Dock icon immediately.
        settings.showsDockIcon = false
        #expect(dockVisibility.hasPendingAccessoryHide)
        state.appActive = false
        center.post(name: NSApplication.didResignActiveNotification, object: sender)
        #expect(!dockVisibility.hasPendingAccessoryHide)
        #expect(state.policy == .accessory)
        #expect(state.policyChanges == [.regular, .accessory])

        // 5. Turning ON then OFF and closing the Settings window hides the Dock icon on close.
        state.appActive = true
        settings.showsDockIcon = true
        settings.showsDockIcon = false
        #expect(state.policy == .regular)
        #expect(dockVisibility.hasPendingAccessoryHide)

        let shortcuts = PanelShortcuts(defaults: defaults)
        let controller = NotchController(settings: settings, shortcuts: shortcuts)
        let updates = AppUpdates(settings: settings)
        let preferences = PreferencesWindowController(
            settings: settings,
            shortcuts: shortcuts,
            controller: controller,
            updates: updates,
            uninstall: {}
        )
        preferences.onWindowDidLeaveForeground = { dockVisibility.flushPendingAccessoryHide() }
        preferences.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(!dockVisibility.hasPendingAccessoryHide)
        #expect(state.policy == .accessory)
        #expect(state.policyChanges == [.regular, .accessory, .regular, .accessory])

        // 6. Turning OFF when Settings is not visible applies .accessory immediately.
        state.prefsVisible = false
        settings.showsDockIcon = true
        settings.showsDockIcon = false
        #expect(!dockVisibility.hasPendingAccessoryHide)
        #expect(state.policy == .accessory)
    }
}
