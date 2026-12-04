import AppKit
import Testing
@testable import NotchFinder

struct FinderAppCopyTests {
    private struct Fixture {
        let files = FileManager.default
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var source: URL { root.appending(path: "Image/Sample.app") }
        var applications: URL { root.appending(path: "Applications") }
        var destination: URL { applications.appending(path: "Sample.app") }
        var image: URL { root.appending(path: "Sample.dmg") }
        var removedImage: URL { root.appending(path: "Removed.dmg") }

        init() throws {
            let executables = source.appending(path: "Contents/MacOS")
            try files.createDirectory(at: applications, withIntermediateDirectories: true)
            try files.createDirectory(at: executables, withIntermediateDirectories: true)
            let plist = ["CFBundleExecutable": "Sample", "CFBundleIdentifier": "local.notchfinder.sample"]
            try PropertyListEncoder().encode(plist).write(to: source.appending(path: "Contents/Info.plist"))
            let executable = executables.appending(path: "Sample")
            try Data("#!/bin/sh\n".utf8).write(to: executable)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }

        func captureDrag() throws -> FinderAppCopy {
            try #require(FinderAppCopy(source: source, applications: applications))
        }

        func installCopyWithReversibleCleanup() throws -> FinderAppCopy.Cleanup {
            let copy = try captureDrag()
            try Data().write(to: image)
            try files.copyItem(at: source, to: destination)
            let cleanup = FinderAppCopy.Cleanup(after: copy) { [image, removedImage] in
                do { return .init(reversals: [try .move(image, to: removedImage)], warning: nil) }
                catch { return .init(reversals: [], warning: error.localizedDescription) }
            }
            return try #require(cleanup)
        }
    }

    @Test @MainActor func dragMonitoringFollowsTheMouseDownRecipient() throws {
        let finder = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                         mouseCursorPosition: .zero, mouseButton: .left))
        for (pid, expected) in [(finder.processIdentifier, true), (pid_t.max, false)] {
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
            let mouseDown = try #require(NSEvent(cgEvent: event))
            #expect(FinderInstallMonitor.mouseDownBelongsToFinder(mouseDown) == expected)
        }
    }

    @Test @MainActor func globalMouseDownDeliveredToThisProcessUsesTheClickedWindow() throws {
        let finder = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                         mouseCursorPosition: .zero, mouseButton: .left))
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(ProcessInfo.processInfo.processIdentifier))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: 21)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 42)
        let mouseDown = try #require(NSEvent(cgEvent: event))
        for (owner, expected) in [(finder.processIdentifier, true), (ProcessInfo.processInfo.processIdentifier, false)] {
            let result = FinderInstallMonitor.mouseDownBelongsToFinder(mouseDown) { $0 == 42 ? owner : nil }
            #expect(result == expected)
        }
    }

    @Test func cleanupRequiresANewCompleteIndependentCopyOfTheDraggedBundle() throws {
        let fixture = try Fixture()
        let files = fixture.files
        let source = fixture.source
        let destination = fixture.destination
        defer { try? files.removeItem(at: fixture.root) }
        func ready(_ copy: FinderAppCopy) -> Bool {
            FinderAppCopy.Cleanup(after: copy) { .init(reversals: [], warning: nil) } != nil
        }

        let first = try fixture.captureDrag()
        #expect(!ready(first))
        try files.createSymbolicLink(at: destination, withDestinationURL: source)
        #expect(!ready(first))
        try files.removeItem(at: destination)
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        #expect(!ready(first))
        try files.copyItem(at: source.appending(path: "Contents"), to: destination.appending(path: "Contents"))
        #expect(ready(first))

        let replacement = try fixture.captureDrag()
        #expect(!ready(replacement))
        try files.moveItem(at: destination, to: fixture.root.appending(path: "Old.app"))
        try files.copyItem(at: source, to: destination)
        #expect(ready(replacement))

        try files.moveItem(at: source, to: fixture.root.appending(path: "Original.app"))
        try files.copyItem(at: destination, to: source)
        #expect(!ready(replacement))
    }

    enum QueuedCopy: CaseIterable { case valid, cancelled, modified, replaced }

    @Test @MainActor func idleCleanupSkipsACopyModifiedAfterVerification() async throws {
        let fixture = try Fixture()
        defer { try? fixture.files.removeItem(at: fixture.root) }
        let cleanup = try fixture.installCopyWithReversibleCleanup()
        try Data([0]).write(to: fixture.destination.appending(path: "Contents/MacOS/Sample"))
        let domain = fixture.root.lastPathComponent
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let browser = FileBrowser(initialDirectory: fixture.root, settings: NotchSettings(defaults: defaults))
        await browser.finishFinderInstall(cleanup)
        #expect(fixture.files.fileExists(atPath: fixture.image.path))
        #expect(!browser.isUpdatingFiles && !browser.fileHistory.canReplay(.undo))
    }

    @Test(arguments: QueuedCopy.allCases, [true, false]) @MainActor
    func finderCleanupSharesTheReservationAndUndoHistory(_ state: QueuedCopy, panelVisible: Bool) async throws {
        let fixture = try Fixture()
        defer { try? fixture.files.removeItem(at: fixture.root) }
        let domain = fixture.root.lastPathComponent
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: fixture.root.appending(path: "history"))
        let tabs = BrowserTabs(initialDirectory: fixture.root, settings: NotchSettings(defaults: defaults), clipboardHistory: clipboard)
        tabs.setPanelVisible(panelVisible)
        defer { tabs.setPanelVisible(false) }
        let browser = tabs.active.browser
        let history = browser.fileHistory
        let cleanup = try fixture.installCopyWithReversibleCleanup()

        let finishFirst = try #require(history.reserve(from: browser))
        let (started, signal) = AsyncStream<Void>.makeStream()
        let pending = Task {
            signal.yield()
            signal.finish()
            await browser.finishFinderInstall(cleanup)
        }
        for await _ in started { break }
        #expect(fixture.files.fileExists(atPath: fixture.image.path))
        switch state {
        case .valid: break
        case .cancelled: pending.cancel()
        case .modified: try Data().write(to: fixture.destination.appending(path: "AnotherFile"))
        case .replaced:
            try fixture.files.moveItem(at: fixture.destination, to: fixture.root.appending(path: "Moved.app"))
            try fixture.files.copyItem(at: fixture.source, to: fixture.destination)
        }

        var replied = false
        let deferred = history.deferQuitIfRunning {
            #expect(!history.isRunning)
            #expect(history.canReplay(.undo) == (state == .valid))
            replied = true
        }
        #expect(deferred)
        finishFirst { .files("Earlier operation failed") }
        await pending.value
        #expect(replied)
        tabs.setPanelVisible(true)
        #expect(browser.openError == "Earlier operation failed")
        #expect(fixture.files.fileExists(atPath: fixture.image.path) == (state != .valid))
        #expect(fixture.files.fileExists(atPath: fixture.removedImage.path) == (state == .valid))
        if state == .valid {
            #expect(await history.replay(.undo) == nil)
            #expect(fixture.files.fileExists(atPath: fixture.image.path))
            #expect(fixture.files.fileExists(atPath: fixture.destination.path))
        }
    }
}
