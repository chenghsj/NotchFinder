import AppKit

/// Captured during the drag, before Finder creates or replaces the destination.
struct FinderAppCopy: Sendable {
    let source: URL
    let destination: URL
    private let sourceID: FileReversal.Identity
    private let previousDestination: FileReversal.Identity?

    init?(source: URL, applications: URL) {
        guard DiskImageInstall.canInstall(source, into: applications),
              let sourceID = try? FileReversal.Identity(at: source), sourceID.isDirectory else { return nil }
        self.source = source
        self.sourceID = sourceID
        destination = applications.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        do { previousDestination = try FileReversal.Identity(at: destination) }
        catch is FileReversal.MissingItem { previousDestination = nil }
        catch { return nil }
    }

    func hasCompleted() -> Bool {
        guard let installed = try? FileReversal.Identity(at: destination), installed.isDirectory, installed != previousDestination,
              (try? FileReversal.Identity(at: source)) == sourceID,
              Bundle(url: source)?.executableURL != nil,
              FileManager.default.contentsEqual(atPath: source.path, andPath: destination.path) else { return false }
        return (try? FileReversal.Identity(at: destination)) == installed && (try? FileReversal.Identity(at: source)) == sourceID
    }
}

@MainActor
final class FinderInstallMonitor {
    private let applications = DiskImageInstall.applicationsDirectory
    private var mouseMonitor: Any?
    private var dragTracking: Task<Void, Never>?
    private var dragChangeCount = 0
    private var tasks: [URL: Task<Void, Never>] = [:]
    var didFinish: ((DiskImageInstall.Outcome) -> Void)?

    func start() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            self?.trackMouseDown()
        }
    }

    private func trackMouseDown() {
        dragTracking?.cancel()
        dragChangeCount = NSPasteboard(name: .drag).changeCount
        dragTracking = Task { [weak self] in
            while !Task.isCancelled, NSEvent.pressedMouseButtons & 1 != 0 {
                self?.sampleDrag()
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    private func sampleDrag() {
        let board = NSPasteboard(name: .drag)
        let count = board.changeCount
        guard count != dragChangeCount else { return }
        dragChangeCount = count
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder",
              let urls = FileDropRegion.urls(from: board) else { return }
        // A later drag of the same name supersedes an earlier, possibly cancelled install.
        for url in urls {
            let target = applications.appendingPathComponent(url.lastPathComponent, isDirectory: true)
            tasks.removeValue(forKey: target)?.cancel()
        }
        guard urls.count == 1, let copy = FinderAppCopy(source: urls[0], applications: applications) else { return }
        tasks[copy.destination] = Task { [weak self] in
            let outcome = await Self.watch(copy)
            guard !Task.isCancelled, let self else { return }
            tasks.removeValue(forKey: copy.destination)
            if let outcome { didFinish?(outcome) }
        }
    }

    func stop() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        dragTracking?.cancel()
        dragTracking = nil
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }

    private static func watch(_ copy: FinderAppCopy) async -> DiskImageInstall.Outcome? {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var debounce: Task<Void, Never>?
        func directoryChanged() {
            debounce?.cancel()
            debounce = Task {
                // Finder may publish the directory before it finishes writing the bundle.
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                continuation.yield()
                // Expire cancelled drags. Activity during a long copy restarts this deadline.
                try? await Task.sleep(for: .seconds(300))
                if !Task.isCancelled { continuation.finish() }
            }
        }
        let path = copy.destination.path
        let monitor = FolderChangeMonitor(directories: [copy.destination.deletingLastPathComponent()]) { paths, rescan in
            if rescan || paths.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) { directoryChanged() }
        }
        directoryChanged()
        defer {
            withExtendedLifetime(monitor) {}
            debounce?.cancel()
            continuation.finish()
        }
        let worker = Task.detached(priority: .utility) { () -> DiskImageInstall.Outcome? in
            let candidate = Result { try DiskImageInstall.Cleanup(containing: copy.source) }
            if case .success(nil) = candidate { return nil }
            for await _ in changes {
                guard !Task.isCancelled else { return nil }
                guard copy.hasCompleted() else { continue }
                do {
                    guard let cleanup = try candidate.get() else { return nil }
                    return DiskImageInstall.Outcome(reversals: [try cleanup.perform()], warning: nil)
                } catch {
                    return DiskImageInstall.Outcome(reversals: [], warning:
                        L10n.text("已安裝「%@」，安裝磁碟清理未完成：%@", copy.source.lastPathComponent, error.localizedDescription))
                }
            }
            return nil
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
