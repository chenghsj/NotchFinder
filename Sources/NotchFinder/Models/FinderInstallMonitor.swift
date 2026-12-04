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

    private func completedDestination() -> FileReversal.Identity? {
        guard let installed = try? FileReversal.Identity(at: destination), installed.isDirectory, installed != previousDestination,
              (try? FileReversal.Identity(at: source)) == sourceID,
              Bundle(url: source)?.executableURL != nil,
              FileManager.default.contentsEqual(atPath: source.path, andPath: destination.path),
              (try? FileReversal.Identity(at: destination)) == installed,
              (try? FileReversal.Identity(at: source)) == sourceID else { return nil }
        return installed
    }

    struct Cleanup: Sendable {
        private let copy: FinderAppCopy
        private let installed: FileReversal.Identity
        private let cleanImage: @Sendable () -> DiskImageInstall.Outcome

        init?(after copy: FinderAppCopy, cleanImage: @escaping @Sendable () -> DiskImageInstall.Outcome) {
            guard let installed = copy.completedDestination() else { return nil }
            self.copy = copy
            self.installed = installed
            self.cleanImage = cleanImage
        }

        func perform() -> DiskImageInstall.Outcome? {
            guard !Task.isCancelled, copy.completedDestination() == installed else { return nil }
            guard !Task.isCancelled else { return nil } // Comparing a large bundle can take time.
            return cleanImage()
        }
    }
}

@MainActor
final class FinderInstallMonitor {
    private let applications = DiskImageInstall.applicationsDirectory
    private var mouseMonitor: Any?
    private var dragTracking: Task<Void, Never>?
    private var dragChangeCount = 0
    private var tasks: [URL: Task<Void, Never>] = [:]
    var copyDidComplete: ((FinderAppCopy.Cleanup) async -> Void)?

    func start() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.trackMouseDown(event)
        }
    }

    // The clicked Finder window can still be behind another active app at mouse-down.
    static func mouseDownBelongsToFinder(_ event: NSEvent, windowOwner: (CGWindowID) -> pid_t? = ownerPID) -> Bool? {
        let cgEvent = event.cgEvent
        // AppKit may address the global event copy to this monitor's own process.
        if let rawPID = cgEvent?.getIntegerValueField(.eventTargetUnixProcessID),
           let pid = pid_t(exactly: rawPID), pid > 0, pid != ProcessInfo.processInfo.processIdentifier {
            return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder"
        }
        let windows = [cgEvent?.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent),
                       cgEvent?.getIntegerValueField(.mouseEventWindowUnderMousePointer), Int64(event.windowNumber)]
        var checked = Set<CGWindowID>()
        for number in windows.compactMap({ $0 }) where number > 0 {
            if let id = CGWindowID(exactly: number), checked.insert(id).inserted, let pid = windowOwner(id) {
                return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder"
            }
        }
        return nil
    }

    private nonisolated static func ownerPID(for window: CGWindowID) -> pid_t? {
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, window) as? [[String: Any]]
        return info?.first?[kCGWindowOwnerPID as String] as? pid_t
    }

    private static var finderIsActive: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
    }

    private func trackMouseDown(_ event: NSEvent) {
        dragTracking?.cancel()
        let finderTarget = Self.mouseDownBelongsToFinder(event)
        guard finderTarget ?? Self.finderIsActive else { return }
        dragChangeCount = NSPasteboard(name: .drag).changeCount
        dragTracking = Task { [weak self] in
            while !Task.isCancelled, NSEvent.pressedMouseButtons & 1 != 0 {
                self?.sampleDrag(confirmedFinderTarget: finderTarget == true)
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    private func sampleDrag(confirmedFinderTarget: Bool) {
        let board = NSPasteboard(name: .drag)
        let count = board.changeCount
        guard count != dragChangeCount else { return }
        dragChangeCount = count
        guard confirmedFinderTarget || Self.finderIsActive, let urls = FileDropRegion.urls(from: board) else { return }
        // A later drag of the same name supersedes an earlier, possibly cancelled install.
        for url in urls {
            let target = applications.appendingPathComponent(url.lastPathComponent, isDirectory: true)
            tasks.removeValue(forKey: target)?.cancel()
        }
        guard urls.count == 1, let copy = FinderAppCopy(source: urls[0], applications: applications) else { return }
        tasks[copy.destination] = Task { [weak self] in
            if let cleanup = await Self.watch(copy), !Task.isCancelled {
                await self?.copyDidComplete?(cleanup)
            }
            if !Task.isCancelled { self?.tasks.removeValue(forKey: copy.destination) }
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

    private static func watch(_ copy: FinderAppCopy) async -> FinderAppCopy.Cleanup? {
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
        let worker = Task.detached(priority: .utility) { () -> FinderAppCopy.Cleanup? in
            let candidate = Result { try DiskImageInstall.Cleanup(containing: copy.source) }
            if case .success(nil) = candidate { return nil }
            for await _ in changes {
                guard !Task.isCancelled else { return nil }
                if let cleanup = FinderAppCopy.Cleanup(after: copy, cleanImage: {
                    DiskImageInstall.finishCleanup(candidate, for: copy.source)
                }) { return cleanup }
            }
            return nil
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
