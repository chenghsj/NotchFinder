import Foundation
import Sparkle
import Testing
@testable import NotchFinder

struct GitHubReleaseTests {
    @Test @MainActor func updateProgressShowsOnlyCompletedWholePercentages() {
        let progress = UpdateProgressWindow()
        #expect(progress.percentageText == nil)
        progress.expectedBytes = 5_441_237

        for (received, wholePercent) in [(131_072, 2), (145_000, 2), (5_441_236, 99), (5_441_237, 100)] {
            progress.receivedBytes = UInt64(received)
            let expectedText = (Double(wholePercent) / 100).formatted(.percent.locale(L10n.locale))
            #expect(progress.percentageText == expectedText)
            #expect(progress.fraction == Double(received) / Double(progress.expectedBytes))
        }
    }

    @Test func laterRemembersOnlyTheSelectedBuildUntilItsDeadline() throws {
        let domain = "NotchFinderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let day: TimeInterval = 24 * 60 * 60
        let schedule = UpdateSchedule(defaults: defaults)
        defaults.set("v0.1.2", forKey: "lastNotifiedUpdateTag")
        #expect(!schedule.isDeferred("3", now: now))
        schedule.remindLater(about: "3", now: now)

        let reloaded = UpdateSchedule(defaults: try #require(UserDefaults(suiteName: domain)))
        #expect(!reloaded.isDeferred("4", now: now))
        #expect(reloaded.isDeferred("3", now: now.addingTimeInterval(day - 1)))
        #expect(reloaded.nextCheckDelay(after: nil, now: now.addingTimeInterval(day - 1)) == 1)
        #expect(!reloaded.isDeferred("3", now: now.addingTimeInterval(day)))
        #expect(reloaded.nextCheckDelay(after: nil, now: now.addingTimeInterval(day)) == day)
    }

    @Test func transientNetworkFailuresRetryThenReturnToDailyChecks() throws {
        let domain = "NotchFinderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let schedule = UpdateSchedule(defaults: defaults)
        let day: TimeInterval = 24 * 60 * 60
        let offline = NSError(domain: "SUSparkleErrorDomain", code: 2001,
                              userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)])
        #expect(schedule.nextCheckDelay(after: offline) == 15 * 60)
        #expect(schedule.nextCheckDelay(after: URLError(.timedOut)) == 15 * 60)
        #expect(schedule.nextCheckDelay(after: nil) == day)
        #expect(schedule.nextCheckDelay(after: URLError(.cancelled)) == day)
        #expect(schedule.nextCheckDelay(after: URLError(.serverCertificateUntrusted)) == day)
        #expect(schedule.nextCheckDelay(after: NSError(domain: "SUSparkleErrorDomain", code: 3001)) == day)
    }

    @Test @MainActor func cancellingManualCheckKeepsTheOriginalBackgroundRetryDeadline() throws {
        let domain = "NotchFinderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let updates = AppUpdates(settings: NotchSettings(defaults: defaults))
        updates.restart()
        defer { updates.stop() }

        let due = try #require(updates.nextCheckDeadline)
        #expect(due <= .now)
        updates.checkFinished(.cancelled)
        #expect(updates.nextCheckDeadline == due)

        let beforeFailure = ContinuousClock.now
        updates.checkFinished(.completed(URLError(.timedOut)))
        let retry = try #require(updates.nextCheckDeadline)
        #expect(retry >= beforeFailure + .seconds(15 * 60))
        #expect(retry <= .now + .seconds(15 * 60))
        updates.checkFinished(.cancelled)
        #expect(updates.nextCheckDeadline == retry)

        updates.checkFinished(.completed(nil))
        let daily = try #require(updates.nextCheckDeadline)
        #expect(daily >= beforeFailure + .seconds(24 * 60 * 60))

        updates.stop()
        updates.checkFinished(.cancelled)
        #expect(updates.nextCheckDeadline == nil)
    }

    @Test @MainActor func cancelledDriverDismissesLateResultsUntilSparkleFinishes() throws {
        let domain = "NotchFinderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let driver = PreviewUpdateDriver(settings: NotchSettings(defaults: defaults),
                                         lifecycle: AutomaticUpdateLifecycle { _ in },
                                         schedule: UpdateSchedule(defaults: defaults))
        driver.phase = .manual
        var cancellations = 0
        driver.cancelManualCheck { cancellations += 1 }
        driver.cancelManualCheck { cancellations += 1 }
        #expect(cancellations == 1)

        let archive = NSKeyedArchiver(requiringSecureCoding: true)
        archive.encode(SPUUserUpdateStage.notDownloaded.rawValue, forKey: "SPUUserUpdateStateStage")
        archive.encode(true, forKey: "SPUUserUpdateStateUserInitiated")
        let decoder = try NSKeyedUnarchiver(forReadingFrom: archive.encodedData)
        let state = try #require(SPUUserUpdateState(coder: decoder))
        var choices: [SPUUserUpdateChoice] = []
        driver.showUpdateFound(with: .empty(), state: state) { choices.append($0) }
        #expect(choices == [.dismiss])

        var acknowledgements = 0
        let lateError = URLError(.timedOut)
        driver.showUpdateNotFoundWithError(lateError) { acknowledgements += 1 }
        driver.showUpdaterError(lateError) { acknowledgements += 1 }
        #expect(acknowledgements == 2)
        guard case .cancelled = driver.finish(error: lateError) else {
            Issue.record("A late error overwrote the user's cancellation")
            return
        }
        #expect(driver.phase == nil)
        driver.phase = .manual
        guard case .completed(let error) = driver.finish(error: lateError) else {
            Issue.record("Cancellation leaked into the next check")
            return
        }
        #expect((error as? URLError)?.code == .timedOut)
    }

    @Test @MainActor func updatePreferencesPersistAndAutomaticUpdatesAreOptIn() throws {
        let domain = "NotchFinderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = NotchSettings(defaults: defaults)

        #expect(settings.checksForUpdates)
        #expect(!settings.automaticallyUpdates)
        settings.checksForUpdates = false
        settings.automaticallyUpdates = true

        let reloaded = NotchSettings(defaults: defaults)
        #expect(!reloaded.checksForUpdates)
        #expect(reloaded.automaticallyUpdates)
        #expect(!reloaded.installsUpdatesOnQuit)
        reloaded.checksForUpdates = true
        #expect(reloaded.installsUpdatesOnQuit)
        reloaded.automaticallyUpdates = false
        #expect(!reloaded.installsUpdatesOnQuit)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor func automaticUpdatesMigrateLegacyPreferences(downloads: Bool, installs: Bool) throws {
        let domain = "NotchFinderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(downloads, forKey: "automaticallyDownloadsUpdates")
        defaults.set(installs, forKey: "automaticallyInstallsUpdates")

        let settings = NotchSettings(defaults: defaults)
        #expect(settings.automaticallyUpdates == (downloads && installs))
        settings.automaticallyUpdates = true
        settings.automaticallyUpdates = false
        #expect(!NotchSettings(defaults: defaults).automaticallyUpdates)
    }

    @Test @MainActor func automaticUpdateCancelsDownloadAndRetriesAfterReenable() {
        var cancelled = 0
        var checks = 0
        let lifecycle = AutomaticUpdateLifecycle { _ in }
        lifecycle.setEnabled(true)
        lifecycle.check { checks += 1 }
        lifecycle.didStartDownload { cancelled += 1 }
        lifecycle.setEnabled(false)
        lifecycle.setEnabled(false)
        #expect(cancelled == 1)
        #expect(!lifecycle.acceptsUpdate)

        lifecycle.setEnabled(true)
        lifecycle.check { checks += 1 }
        #expect(checks == 1)
        lifecycle.didFinish()
        #expect(checks == 2)
        #expect(lifecycle.acceptsUpdate)
    }

    @Test @MainActor func automaticUpdateWaitsForExtractionCancellationBeforeQuitting() {
        var skipped = 0
        var quitReplies = 0
        var repeatedCheck = false
        let lifecycle = AutomaticUpdateLifecycle { _ in }
        lifecycle.setEnabled(true)
        lifecycle.didStartExtraction()
        lifecycle.setEnabled(false)
        lifecycle.setEnabled(true)
        lifecycle.check { repeatedCheck = true }
        #expect(lifecycle.deferQuitForCancellation { quitReplies += 1 })
        lifecycle.readyToInstall(install: { Issue.record("Cancelled update was installed") }, skip: { skipped += 1 })
        #expect(skipped == 1)
        #expect(quitReplies == 0)
        lifecycle.didFinish()
        lifecycle.didFinish()
        #expect(quitReplies == 1)
        #expect(!repeatedCheck)
    }

    @Test @MainActor func optingOutSkipsAnAlreadyPreparedUpdate() {
        var ready = false
        var skipped = 0
        let lifecycle = AutomaticUpdateLifecycle { ready = $0 }
        lifecycle.setEnabled(true)
        lifecycle.readyToInstall(install: { Issue.record("Opted-out update was installed") }, skip: { skipped += 1 })
        #expect(ready)
        #expect(!lifecycle.deferQuitForCancellation {})
        lifecycle.setEnabled(false)
        #expect(!ready)
        #expect(skipped == 1)
    }

    @Test @MainActor func manuallyInstallingPreparedUpdateRepliesOnlyOnce() {
        var ready = false
        var installed = 0
        let lifecycle = AutomaticUpdateLifecycle { ready = $0 }
        lifecycle.setEnabled(true)
        lifecycle.readyToInstall(install: { installed += 1 }, skip: { Issue.record("Confirmed update was skipped") })
        lifecycle.installNow()
        lifecycle.installNow()
        lifecycle.setEnabled(false)
        #expect(installed == 1)
        #expect(!ready)
    }

    @Test func updaterAcceptsOnlyTheProjectsGitHubReleaseDMGs() throws {
        for url in [
            "http://github.com/chenghsj/NotchFinder/releases/download/v0.1.1/update.dmg",
            "https://github.com/chenghsj/OtherProject/releases/download/v0.1.1/update.dmg",
            "https://github.com/chenghsj/NotchFinder/releases/download/v0.1.1/update.pkg",
            "https://other.example/chenghsj/NotchFinder/releases/download/v0.1.1/update.dmg"
        ] {
            #expect(!GitHubRelease.isReleaseDMG(try #require(URL(string: url))))
        }
        let official = try #require(URL(string: "https://github.com/chenghsj/NotchFinder/releases/download/v0.1.1/update.dmg"))
        #expect(GitHubRelease.isReleaseDMG(official))
    }
}
