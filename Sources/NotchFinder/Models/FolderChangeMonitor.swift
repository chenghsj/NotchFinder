import CoreServices
import Foundation

// A directory vnode reports entry changes even when delivery of the recursive
// FSEvents stream is delayed. FSEvents still covers file edits and metadata.
final class DirectoryEntryMonitor {
    private let source: DispatchSourceFileSystemObject

    @MainActor
    init?(folder: URL, changed: @escaping @MainActor (_ invalidated: Bool) -> Void) {
        let fd = open(folder.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let invalidations: DispatchSource.FileSystemEvent = [.rename, .delete, .revoke]
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: invalidations.union(.write), queue: .main
        )
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let invalidated = !source.data.isDisjoint(with: invalidations)
            MainActor.assumeIsolated { changed(invalidated) }
        }
        source.activate()
    }

    deinit { source.cancel() }
}

@MainActor
final class FolderChangeMonitor {
    private nonisolated static let queue = DispatchQueue(label: "local.notchfinder.folder-events", qos: .utility)
    private let stream = Stream()
    private let receive: @MainActor ([String], Bool) -> Void

    init(directories: Set<URL>, onFailure: @escaping @MainActor () -> Void = {},
         receive: @escaping @MainActor ([String], Bool) -> Void) {
        self.receive = receive
        // Even querying the current event ID can block for seconds. Keep the
        // entire interaction with the FSEvents daemon off the main thread.
        Self.queue.async { [weak self, stream] in
            guard self != nil else { return }
            let started = stream.start(directories) { [weak self] paths, rescan in
                self?.receive(paths, rescan)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Edits to existing files can fall between the initial read and startup.
                if started { self.receive([], true) }
                else { onFailure() }
            }
        }
    }

    deinit {
        Self.queue.async { [stream] in stream.stop() }
    }

    // Only the serial queue touches the stream handle, including when the panel
    // closes during start. Only the resulting notifications go to the main actor.
    private final class Stream: @unchecked Sendable {
        private var handle: FSEventStreamRef?

        func start(_ directories: Set<URL>, receive: @escaping @MainActor ([String], Bool) -> Void) -> Bool {
            let receiver = Receiver(receive)
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(receiver).toOpaque(),
                retain: { pointer in
                    guard let pointer else { return nil }
                    return UnsafeRawPointer(Unmanaged<Receiver>.fromOpaque(pointer).retain().toOpaque())
                },
                release: { pointer in
                    if let pointer { Unmanaged<Receiver>.fromOpaque(pointer).release() }
                },
                copyDescription: nil
            )
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents |
                kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagIgnoreSelf
            )
            let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
                guard let info,
                      let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] else { return }
                let events = UnsafeBufferPointer(start: flags, count: count)
                let rescans = FSEventStreamEventFlags(
                    kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged |
                    kFSEventStreamEventFlagUnmount | kFSEventStreamEventFlagEventIdsWrapped
                )
                let rescan = events.contains { $0 & rescans != 0 }
                let receiver = Unmanaged<Receiver>.fromOpaque(info).takeUnretainedValue()
                DispatchQueue.main.async { receiver.receive(paths, rescan) }
            }
            let paths = directories.map { $0.resolvingSymlinksInPath().path }
            guard let stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                                    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, flags) else { return false }
            FSEventStreamSetDispatchQueue(stream, FolderChangeMonitor.queue)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                return false
            }
            handle = stream
            return true
        }

        func stop() {
            guard let handle else { return }
            FSEventStreamStop(handle)
            FSEventStreamInvalidate(handle)
            FSEventStreamRelease(handle)
            self.handle = nil
        }
    }

    private final class Receiver: Sendable {
        let receive: @MainActor ([String], Bool) -> Void

        init(_ receive: @escaping @MainActor ([String], Bool) -> Void) {
            self.receive = receive
        }
    }
}
