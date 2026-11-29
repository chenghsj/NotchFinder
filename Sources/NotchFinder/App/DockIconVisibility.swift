import AppKit

@MainActor
final class DockIconVisibility {
    @MainActor
    struct Environment {
        var currentPolicy: @MainActor () -> NSApplication.ActivationPolicy
        var setPolicy: @MainActor (NSApplication.ActivationPolicy) -> Bool
        var isApplicationActive: @MainActor () -> Bool
        var isPreferencesVisible: @MainActor () -> Bool
        var notificationCenter: NotificationCenter
        var notificationObject: AnyObject?

        static func live(
            application: NSApplication,
            isPreferencesVisible: @escaping @MainActor () -> Bool
        ) -> Self {
            Self(
                currentPolicy: { application.activationPolicy() },
                setPolicy: { application.setActivationPolicy($0) },
                isApplicationActive: { application.isActive },
                isPreferencesVisible: isPreferencesVisible,
                notificationCenter: .default,
                notificationObject: application
            )
        }
    }

    private let settings: NotchSettings
    private let environment: Environment
    private let notificationCenter: NotificationCenter
    nonisolated(unsafe) private var resignActiveObserver: NSObjectProtocol?
    private(set) var hasPendingAccessoryHide = false

    init(settings: NotchSettings, environment: Environment) {
        self.settings = settings
        self.environment = environment
        self.notificationCenter = environment.notificationCenter
        applyVisibility(settings.showsDockIcon)
        settings.dockIconVisibilityDidChange = { [weak self] visible in
            self?.applyVisibility(visible)
        }
    }

    convenience init(
        settings: NotchSettings,
        application: NSApplication,
        isPreferencesVisible: @escaping @MainActor () -> Bool
    ) {
        self.init(
            settings: settings,
            environment: .live(application: application, isPreferencesVisible: isPreferencesVisible)
        )
    }

    deinit {
        if let resignActiveObserver {
            notificationCenter.removeObserver(resignActiveObserver)
        }
    }

    func applyVisibility(_ visible: Bool) {
        if visible {
            clearPendingAccessoryHide()
            if environment.currentPolicy() != .regular {
                _ = environment.setPolicy(.regular)
            }
            return
        }

        guard environment.currentPolicy() != .accessory else {
            clearPendingAccessoryHide()
            return
        }

        if environment.isApplicationActive() && environment.isPreferencesVisible() {
            deferAccessoryHideUntilLeavingPreferences()
        } else {
            clearPendingAccessoryHide()
            _ = environment.setPolicy(.accessory)
        }
    }

    func flushPendingAccessoryHide() {
        guard hasPendingAccessoryHide else { return }
        clearPendingAccessoryHide()
        guard !settings.showsDockIcon, environment.currentPolicy() != .accessory else { return }
        _ = environment.setPolicy(.accessory)
    }

    private func deferAccessoryHideUntilLeavingPreferences() {
        hasPendingAccessoryHide = true
        guard resignActiveObserver == nil else { return }
        resignActiveObserver = environment.notificationCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: environment.notificationObject,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPendingAccessoryHide()
            }
        }
    }

    private func clearPendingAccessoryHide() {
        hasPendingAccessoryHide = false
        if let resignActiveObserver {
            environment.notificationCenter.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }
}
