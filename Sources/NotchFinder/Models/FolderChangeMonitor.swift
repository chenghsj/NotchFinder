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

final class FolderChangeMonitor {
    private final class Receiver {
        let receive: @MainActor ([String], Bool) -> Void

        init(_ receive: @escaping @MainActor ([String], Bool) -> Void) {
            self.receive = receive
        }
    }

    private let stream: FSEventStreamRef

    @MainActor
    init?(directories: Set<URL>, receive: @escaping @MainActor ([String], Bool) -> Void) {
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
            let rescans = FSEventStreamEventFlags(
                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUnmount
            )
            let rescan = UnsafeBufferPointer(start: flags, count: count).contains { $0 & rescans != 0 }
            let receiver = Unmanaged<Receiver>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { receiver.receive(paths, rescan) }
        }
        let paths = directories.map { $0.resolvingSymlinksInPath().path }
        guard let stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, flags) else { return nil }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
