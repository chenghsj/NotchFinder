import Foundation

/// One Open command can finish in stages. Keep its failures together even when
/// extraction has to wait for a file operation from a different tab.
struct OpenSelection {
    private struct Target: Sendable {
        let url: URL
        let name: String
        let identity: FileReversal.Identity?
    }

    private var extracted: [URL] = []
    private var reversals: [FileReversal] = []
    private var delegated: [Target] = []
    private var failures: [String] = []
    private var message: String? { failures.isEmpty ? nil : failures.joined(separator: "\n") }

    @MainActor
    static func open(_ entries: [FileEntry], in browser: FileBrowser) {
        let history = browser.fileHistory
        let origin = browser.destination
        let trash = browser.trashLocation
        let openURL = browser.openExternalURL
        let queued = history.isRunning
        var archives: [Target] = []
        var selection = Self()
        for entry in entries {
            if !entry.isFolder, ArchiveExtraction.shouldExtractInPlace(
                entry.url, trashDirectory: browser.sidebar.trashDirectory,
                defaultApplicationBundleID: browser.defaultApplicationBundleIdentifier
            ) {
                let identity = queued ? try? FileReversal.Identity(at: entry.url.resolvingSymlinksInPath()) : nil
                archives.append(Target(url: entry.url, name: entry.name, identity: identity))
            } else {
                selection.openExternally(entry.url, name: entry.name, using: openURL)
            }
        }
        guard !archives.isEmpty else {
            if let message = selection.message { browser.showOperationMessage(message) }
            return
        }

        history.enqueue(from: browser) { [archives, selection] in
            var result = await Task.detached(priority: .userInitiated) {
                var result = selection
                for target in archives { result.extract(target, queued: queued, trash: trash) }
                return result
            }.value
            history.record(result.reversals)
            for target in result.delegated {
                result.openExternally(target.url, name: target.name, using: openURL)
            }
            return .extracted(from: origin, items: result.extracted, message: result.message)
        }
    }

    @MainActor
    private mutating func openExternally(_ url: URL, name: String, using open: @MainActor (URL) -> Bool) {
        if !open(url) { failures.append(L10n.text("無法開啟「%@」", name)) }
    }

    private mutating func extract(_ target: Target, queued: Bool, trash: FileTrash) {
        do {
            if queued {
                guard let identity = target.identity,
                      try FileReversal.Identity(at: target.url.resolvingSymlinksInPath()) == identity else {
                    throw FileReversal.MissingItem(target.url)
                }
            }
            switch try ArchiveExtraction.extract(target.url, trashLocation: trash) {
            case .extracted(let url, let reversal):
                extracted.append(url)
                reversals.append(reversal)
            case .requiresExternalApplication:
                delegated.append(target)
            }
        } catch let failure as LocalFileOperations.Failure {
            reversals.append(contentsOf: failure.reversals)
            failures.append(failure.localizedDescription)
        } catch {
            failures.append(L10n.text("無法解壓縮「%@」：%@", target.name, error.localizedDescription))
        }
    }
}
