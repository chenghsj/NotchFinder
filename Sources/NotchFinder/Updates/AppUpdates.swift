import Foundation

enum UpdateCheckResult {
    case completed((any Error)?)
    case cancelled
}

@MainActor
final class AppUpdates {
    private let settings: NotchSettings
    private let automaticUpdates: AutomaticUpdateLifecycle
    private let schedule: UpdateSchedule
    private lazy var updater = PreviewUpdater(settings: settings, lifecycle: automaticUpdates, schedule: schedule) {
        [weak self] result in self?.checkFinished(result)
    }
    private var task: Task<Void, Never>?
    private(set) var nextCheckDeadline: ContinuousClock.Instant?

    init(settings: NotchSettings) {
        self.settings = settings
        schedule = UpdateSchedule(defaults: settings.defaults)
        automaticUpdates = AutomaticUpdateLifecycle { [weak settings] ready in
            settings?.updateReadyToInstall = ready
        }
    }

    var manualCheckTitle: String {
        if settings.updateReadyToInstall { return L10n.text("安裝並重新啟動") }
        return updater.actionTitle
    }

    var manualCheckUnavailable: Bool {
        updater.isBusy && !settings.updateReadyToInstall
    }

    func stopForUninstall() {
        stop()
        // A staged automatic update must be discarded before quitting, or Sparkle reinstalls the app.
        automaticUpdates.setEnabled(false)
    }

    func checkManually() {
        if settings.updateReadyToInstall {
            automaticUpdates.installNow()
        } else {
            updater.check(manually: true)
        }
    }

    func restart() {
        stop()
        automaticUpdates.setEnabled(settings.installsUpdatesOnQuit)
        guard ProcessInfo.processInfo.environment["NOTCH_FINDER_TEST_DATA_DIR"] == nil,
              settings.checksForUpdates else { return }
        scheduleCheck(at: .now)
    }

    func checkFinished(_ result: UpdateCheckResult) {
        guard let nextCheckDeadline else { return }
        switch result {
        case .completed(let error):
            scheduleCheck(at: .now + .seconds(schedule.nextCheckDelay(after: error)))
        case .cancelled:
            // The timer may already have fired while Sparkle was busy checking manually.
            scheduleCheck(at: nextCheckDeadline)
        }
    }

    private func scheduleCheck(at deadline: ContinuousClock.Instant) {
        task?.cancel()
        nextCheckDeadline = deadline
        task = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.checkInBackground()
        }
    }

    private func checkInBackground() {
        if settings.installsUpdatesOnQuit {
            automaticUpdates.check { [weak self] in self?.updater.check(manually: false) }
        } else {
            updater.check(manually: false)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        nextCheckDeadline = nil
    }

    func deferQuitForUpdateCancellation(_ reply: @escaping () -> Void) -> Bool {
        automaticUpdates.deferQuitForCancellation(reply)
    }
}
