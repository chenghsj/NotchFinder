import CoreServices
import Foundation
import UniformTypeIdentifiers

enum SpotlightFileSearch {
    enum Scope: Equatable, Sendable {
        case recents, tag(String)
        /// Items below a folder whose file name contains the text.
        case name(String, in: URL)
    }

    /// Enough to show that a search is too broad without reading every match on the disk.
    static let nameMatchLimit = 500

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "*", with: "\\*")
            .replacingOccurrences(of: "?", with: "\\?")
    }

    private static let fallbackRecentsPredicate = """
        (kMDItemLastUsedDate = "*") && (
            (kMDItemContentTypeTree = public.content) ||
            (kMDItemContentTypeTree = "com.microsoft.*"cdw) ||
            (kMDItemContentTypeTree = public.archive)
        )
        """
    private static let finderRecentsPredicate: String = {
        let savedSearch = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app/Contents/Resources")
            .appending(path: "MyLibraries/myDocuments.cannedSearch/Resources/search.savedSearch")
        guard let data = try? Data(contentsOf: savedSearch),
              let search = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let predicate = search["RawQuery"] as? String, !predicate.isEmpty else {
            return fallbackRecentsPredicate
        }
        return predicate
    }()

    static func read(
        in scope: Scope,
        includeHidden: Bool,
        timeout: DispatchTimeInterval = .seconds(5)
    ) async throws -> [FileEntry] {
        try await OneShotQuery(scope: scope, includeHidden: includeHidden, timeout: timeout).run()
    }

    static func updates(in scope: Scope, includeHidden: Bool) -> AsyncThrowingStream<[FileEntry], Error> {
        let (stream, continuation) = AsyncThrowingStream<[FileEntry], Error>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let search = LiveQuery(scope: scope, includeHidden: includeHidden, continuation: continuation)
        continuation.onTermination = { _ in search.stop() }
        search.start()
        return stream
    }

    private static func makeQuery(in scope: Scope) throws -> MDQuery {
        switch scope {
        case .recents:
            let sortFields = [kMDItemLastUsedDate] as CFArray
            guard let query = MDQueryCreate(nil, finderRecentsPredicate as CFString, nil, sortFields)
                    ?? MDQueryCreate(nil, fallbackRecentsPredicate as CFString, nil, sortFields),
                  MDQuerySetSortOptionFlagsForAttribute(query, kMDItemLastUsedDate,
                                                       kMDQueryReverseSortOrderFlag.rawValue) else {
                throw CocoaError(.fileReadUnknown)
            }
            MDQuerySetSearchScope(query, [kMDQueryScopeHome] as CFArray, 0)
            return query
        case .tag(let name):
            let predicate = "kMDItemUserTags == \"\(escaped(name))\""
            guard let query = MDQueryCreate(nil, predicate as CFString, nil, nil) else {
                throw CocoaError(.fileReadUnknown)
            }
            MDQuerySetSearchScope(query, [kMDQueryScopeAllIndexed] as CFArray, 0)
            return query
        case .name(let text, let folder):
            let predicate = "kMDItemFSName == \"*\(escaped(text))*\"cd"
            guard let query = MDQueryCreate(nil, predicate as CFString, nil, nil) else {
                throw CocoaError(.fileReadUnknown)
            }
            MDQuerySetSearchScope(query, [folder.resolvingSymlinksInPath().path] as CFArray, 0)
            MDQuerySetMaxCount(query, nameMatchLimit)
            return query
        }
    }

    private static func readResults(of query: MDQuery, in scope: Scope, includeHidden: Bool) throws -> [FileEntry] {
        let userTagsKey = "kMDItemUserTags" as CFString
        let keys: [CFString] = [
            kMDItemPath, kMDItemDisplayName, kMDItemKind, kMDItemContentType, kMDItemContentTypeTree,
            kMDItemFSSize, kMDItemFSContentChangeDate, kMDItemDateAdded, kMDItemLastUsedDate, kMDItemFSInvisible,
            userTagsKey
        ]
        let manager = FileManager.default
        let dataVolumePrefix = "/System/Volumes/Data"
        let dataVolumePath = if scope == .recents {
            dataVolumePrefix + manager.homeDirectoryForCurrentUser.standardizedFileURL.path + "/"
        } else {
            dataVolumePrefix + "/"
        }
        // Finder's saved search limits results to user files. Keep cloud storage inside Library.
        let libraryPath = manager.urls(for: .libraryDirectory, in: .userDomainMask).first
            .map { $0.standardizedFileURL.path + "/" }
        var seen: Set<URL> = []
        let files = try (0..<MDQueryGetResultCount(query)).compactMap { index -> FileEntry? in
            try Task.checkCancellation()
            guard let pointer = MDQueryGetResultAtIndex(query, index) else { return nil }
            let item = Unmanaged<MDItem>.fromOpaque(pointer).takeUnretainedValue()
            guard let values = MDItemCopyAttributes(item, keys as CFArray) as? [String: Any],
                  let path = values[kMDItemPath as String] as? String,
                  path.hasPrefix("/") else { return nil }
            let filePath = path.hasPrefix(dataVolumePath) ? String(path.dropFirst(dataVolumePrefix.count)) : path
            let lastUsed = values[kMDItemLastUsedDate as String] as? Date
            if scope == .recents {
                guard lastUsed != nil else { return nil }
                if let libraryPath, filePath.hasPrefix(libraryPath),
                   !filePath.hasPrefix(libraryPath + "CloudStorage/"),
                   !filePath.hasPrefix(libraryPath + "Mobile Documents/") { return nil }
            }
            var url = URL(fileURLWithPath: filePath, isDirectory: false).standardizedFileURL
            let hidden = values[kMDItemFSInvisible as String] as? Bool == true
                || url.pathComponents.contains { $0.hasPrefix(".") }
            guard includeHidden || !hidden, seen.insert(url).inserted else { return nil }
            let isLink = values[kMDItemContentType as String] as? String == UTType.symbolicLink.identifier
            let isFolder: Bool
            if scope != .recents {
                let typeTree = values[kMDItemContentTypeTree as String] as? [String]
                if !isLink, let typeTree, !typeTree.contains("public.directory") {
                    isFolder = false
                } else {
                    let target = isLink ? url.resolvingSymlinksInPath() : url
                    let properties = try? target.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                    isFolder = properties?.isDirectory == true && properties?.isPackage == false
                    if isFolder { url = URL(fileURLWithPath: filePath, isDirectory: true).standardizedFileURL }
                }
            } else {
                isFolder = false
            }

            let spotlightTagNames = values[userTagsKey as String] as? [String] ?? []
            let fileTags = spotlightTagNames.isEmpty ? [] : FinderTags.readFileTags(at: url, knownNames: spotlightTagNames)

            return FileEntry(
                url: url,
                name: values[kMDItemDisplayName as String] as? String ?? url.lastPathComponent,
                isFolder: isFolder,
                isSymbolicLink: isLink,
                fileKind: isFolder ? .folder :
                    (values[kMDItemKind as String] as? String).map(FileEntry.FileKind.systemDescription) ?? .file,
                fileSize: isFolder ? -1 : (values[kMDItemFSSize as String] as? NSNumber)?.int64Value ?? -1,
                modified: values[kMDItemFSContentChangeDate as String] as? Date ?? .distantPast,
                added: values[kMDItemDateAdded as String] as? Date ?? .distantPast,
                lastUsed: lastUsed ?? .distantPast,
                tags: fileTags
            )
        }
        guard scope != .recents else { return files }
        return files.sorted { first, second in
            if first.isFolder != second.isFolder { return first.isFolder }
            return first.name.localizedStandardCompare(second.name) == .orderedAscending
        }
    }

    // The query, observer token, timeout, and continuation are confined to this serial queue.
    private final class OneShotQuery: @unchecked Sendable {
        private let queue = DispatchQueue(label: "local.notchfinder.spotlight-read", qos: .userInitiated)
        private let scope: Scope
        private let includeHidden: Bool
        private let timeout: DispatchTimeInterval
        private var query: MDQuery?
        private var observer: NSObjectProtocol?
        private var timeoutWork: DispatchWorkItem?
        private var continuation: CheckedContinuation<[FileEntry], Error>?
        private var finished = false
        private var outcome: Result<[FileEntry], Error>?

        init(scope: Scope, includeHidden: Bool, timeout: DispatchTimeInterval) {
            self.scope = scope
            self.includeHidden = includeHidden
            self.timeout = timeout
        }

        func run() async throws -> [FileEntry] {
            guard !Task.isCancelled else { throw CancellationError() }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.async { [self] in
                        if let outcome {
                            continuation.resume(with: outcome)
                            return
                        }
                        if finished {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        self.continuation = continuation
                        startOnQueue()
                    }
                }
            } onCancel: {
                cancel()
            }
        }

        func cancel() {
            queue.async { [self] in
                finishOnQueue(with: .failure(CancellationError()))
            }
        }

        private func startOnQueue() {
            do {
                let query = try SpotlightFileSearch.makeQuery(in: scope)
                self.query = query
                MDQuerySetDispatchQueue(query, queue)
                observer = NotificationCenter.default.addObserver(
                    forName: .init(kMDQueryDidFinishNotification as String), object: query, queue: nil
                ) { [weak self] _ in
                    guard let self else { return }
                    self.queue.async {
                        self.completeFromQuery()
                    }
                }
                let timeoutWork = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    if case .tag = self.scope {
                        self.finishOnQueue(with: .failure(URLError(.timedOut)))
                    } else {
                        self.finishOnQueue(with: .success([]))
                    }
                }
                self.timeoutWork = timeoutWork
                queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
                guard MDQueryExecute(query, 0) else {
                    throw CocoaError(.fileReadUnknown)
                }
            } catch {
                finishOnQueue(with: .failure(error))
            }
        }

        private func completeFromQuery() {
            guard !finished, let query else { return }
            do {
                let entries = try SpotlightFileSearch.readResults(of: query, in: scope, includeHidden: includeHidden)
                finishOnQueue(with: .success(entries))
            } catch {
                finishOnQueue(with: .failure(error))
            }
        }

        private func finishOnQueue(with result: Result<[FileEntry], Error>) {
            guard !finished else { return }
            finished = true
            outcome = result
            timeoutWork?.cancel()
            timeoutWork = nil
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if let query { MDQueryStop(query) }
            query = nil
            let pending = continuation
            continuation = nil
            pending?.resume(with: result)
        }
    }

    // The query, observer tokens, and result snapshots are confined to this serial queue.
    private final class LiveQuery: @unchecked Sendable {
        private static let updateCoalesceDelay: DispatchTimeInterval = .milliseconds(120)
        private let queue = DispatchQueue(label: "local.notchfinder.spotlight-search", qos: .userInitiated)
        private let scope: Scope
        private let includeHidden: Bool
        private let continuation: AsyncThrowingStream<[FileEntry], Error>.Continuation
        private var query: MDQuery?
        private var observers: [NSObjectProtocol] = []
        private var pendingUpdate: DispatchWorkItem?

        init(scope: Scope, includeHidden: Bool, continuation: AsyncThrowingStream<[FileEntry], Error>.Continuation) {
            self.scope = scope
            self.includeHidden = includeHidden
            self.continuation = continuation
        }

        func start() {
            queue.async { [self] in
                do {
                    let query = try SpotlightFileSearch.makeQuery(in: scope)
                    self.query = query
                    MDQuerySetDispatchQueue(query, self.queue)
                    let finishObserver = NotificationCenter.default.addObserver(
                        forName: .init(kMDQueryDidFinishNotification as String), object: query, queue: nil
                    ) { [weak self] _ in
                        self?.publishImmediately()
                    }
                    let updateObserver = NotificationCenter.default.addObserver(
                        forName: .init(kMDQueryDidUpdateNotification as String), object: query, queue: nil
                    ) { [weak self] _ in
                        self?.scheduleCoalescedPublish()
                    }
                    self.observers = [finishObserver, updateObserver]
                    guard MDQueryExecute(query, CFOptionFlags(kMDQueryWantsUpdates.rawValue)) else {
                        throw CocoaError(.fileReadUnknown)
                    }
                } catch {
                    self.continuation.finish(throwing: error)
                }
            }
        }

        func stop() {
            queue.async {
                self.pendingUpdate?.cancel()
                self.pendingUpdate = nil
                for observer in self.observers { NotificationCenter.default.removeObserver(observer) }
                self.observers.removeAll()
                if let query = self.query { MDQueryStop(query) }
                self.query = nil
            }
        }

        private func publishImmediately() {
            pendingUpdate?.cancel()
            pendingUpdate = nil
            publishResults()
        }

        private func scheduleCoalescedPublish() {
            guard pendingUpdate == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingUpdate = nil
                self.publishResults()
            }
            pendingUpdate = work
            queue.asyncAfter(deadline: .now() + Self.updateCoalesceDelay, execute: work)
        }

        private func publishResults() {
            guard let query else { return }
            MDQueryDisableUpdates(query)
            defer { MDQueryEnableUpdates(query) }
            do {
                continuation.yield(try SpotlightFileSearch.readResults(of: query, in: scope, includeHidden: includeHidden))
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}
