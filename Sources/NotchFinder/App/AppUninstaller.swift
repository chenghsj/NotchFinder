import AppKit
import ServiceManagement

enum AppUninstaller {
    static let helperArgument = "--finish-uninstall"
    static let confirmation = Data("uninstall".utf8)

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct Session {
        let helper: Process
        let pipe: FileHandle

        func confirm() {
            // Keep the write descriptor open so the helper sees EOF only after our process exits.
            try? pipe.write(contentsOf: AppUninstaller.confirmation)
        }

        func cancel() {
            try? pipe.close()
            if helper.isRunning { helper.terminate() }
        }
    }

    @MainActor
    static func prepare(installedBundle: String?, language: InterfaceLanguage) throws -> Session {
        guard let installedBundle, let executable = Bundle.main.executableURL,
              let identifier = Bundle.main.bundleIdentifier else { throw invalidBundle() }
        try validateBundle(identity: installedBundle)
        try requireSingleCopy(identifier: identifier)

        let pipe = Pipe()
        let helper = Process()
        helper.executableURL = executable
        helper.arguments = [helperArgument, installedBundle, language.rawValue, String(ProcessInfo.processInfo.processIdentifier)]
        helper.standardInput = pipe
        do {
            try helper.run()
        } catch {
            try? pipe.fileHandleForWriting.close()
            throw error
        }
        return Session(helper: helper, pipe: pipe.fileHandleForWriting)
    }

    @MainActor
    static func finishAfterQuit() {
        let arguments = CommandLine.arguments
        guard arguments.count == 5, let language = InterfaceLanguage(rawValue: arguments[3]),
              let exitingPID = pid_t(arguments[4]),
              FileHandle.standardInput.readDataToEndOfFile() == confirmation else { return }
        waitForProcessExit(exitingPID)
        L10n.select(language)
        let title = L10n.text("解除安裝未完成")
        let close = L10n.text("確定")
        do {
            try validateBundle(identity: arguments[2])
            guard let identifier = Bundle.main.bundleIdentifier else { throw invalidBundle() }
            // Launch Services can still list the original process after its pipe has closed.
            try requireSingleCopy(identifier: identifier, excluding: exitingPID)
            let library = try FileManager.default.url(for: .libraryDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: false)
            let targets = try dataLocations(identifier: identifier, library: library, bundle: Bundle.main.bundleURL)
            try removeApplication()
            try removeData(at: targets, identifier: identifier)
        } catch {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: close)
            app.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    static func bundleIdentity(at url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { throw invalidBundle() }
        return "\(device):\(inode)"
    }

    private static func validateBundle(identity: String) throws {
        let url = Bundle.main.bundleURL
        guard url.pathExtension.lowercased() == "app",
              try bundleIdentity(at: url) == identity,
              try url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true else {
            throw invalidBundle()
        }
    }

    private static func invalidBundle() -> Failure {
        Failure(L10n.text("請從可寫入的位置開啟要移除的 Notch Finder，再試一次。"))
    }

    @MainActor
    private static func requireSingleCopy(identifier: String, excluding exitingPID: pid_t? = nil) throws {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: {
            $0.processIdentifier != currentPID && $0.processIdentifier != exitingPID && !$0.isTerminated
        }) else { throw Failure(L10n.text("請先結束其他執行中的 Notch Finder，再試一次。")) }
    }

    private static func waitForProcessExit(_ pid: pid_t) {
        guard pid > 0 else { return }
        let deadline = ContinuousClock.now + .seconds(2)
        while kill(pid, 0) == 0 && ContinuousClock.now < deadline {
            usleep(5_000)
        }
    }

    private static func removeApplication() throws {
        let service = SMAppService.mainApp
        let wasRegistered = service.status == .enabled || service.status == .requiresApproval
        if wasRegistered { try service.unregister() }
        do {
            _ = try FileTrash.current.move(Bundle.main.bundleURL)
        } catch let removalError {
            if wasRegistered {
                do { try service.register() }
                catch { throw Failure([removalError, error].map(\.localizedDescription).joined(separator: "\n")) }
            }
            throw removalError
        }
    }

    static func dataLocations(identifier: String, library: URL, bundle: URL) throws -> [URL] {
        let support: URL
        if identifier == "local.notchfinder.app" {
            support = library.appending(path: "Application Support").appending(path: ClipboardHistoryStore.supportFolderName)
        } else {
            // build_and_run.sh gives every test copy its own identity and sibling data directory.
            let directory = bundle.deletingLastPathComponent()
            let suffix = directory.pathExtension
            guard !suffix.isEmpty, directory.lastPathComponent == "notchfinder-test." + suffix,
                  identifier == "local.notchfinder.test." + suffix else { throw invalidBundle() }
            support = directory.appending(path: "data")
        }
        return [
            support,
            library.appending(path: "Caches").appending(path: identifier),
            library.appending(path: "HTTPStorages").appending(path: identifier),
            library.appending(path: "HTTPStorages").appending(path: identifier + ".binarycookies"),
            library.appending(path: "Saved Application State").appending(path: identifier + ".savedState")
        ]
    }

    static func removeData(at locations: [URL], identifier: String) throws {
        var failures: [String] = []
        for url in locations {
            do { try FileManager.default.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { continue }
            catch { failures.append(url.path + "\n" + error.localizedDescription) }
        }
        UserDefaults.standard.removePersistentDomain(forName: identifier)
        guard failures.isEmpty else { throw Failure(failures.joined(separator: "\n\n")) }
    }
}
