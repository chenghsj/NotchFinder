import Foundation
import Observation

@MainActor
@Observable
final class FileOperationHistory {
    enum Completion {
        case files(String?)
        case installed(from: FileBrowser.Destination, into: URL, warning: String?)
        case extracted(from: FileBrowser.Destination, items: [URL], message: String?)
        case finderCleanup(String?)
        case emptiedTrash(String?, TrashRemovalRequest?)

        var message: String? {
            switch self {
            case .files(let message), .installed(_, _, let message), .extracted(_, _, let message),
                 .finderCleanup(let message), .emptiedTrash(let message, _): message
            }
        }
    }

    @ObservationIgnored var deliver: ((Completion) -> Void)?
    @MainActor @Observable
    final class TrashProgress {
        var current = TrashEmptyingProgress.preparing
    }

    @ObservationIgnored private var pendingQuit: (() -> Void)?
    @ObservationIgnored private var waitingOperations: [@MainActor () -> Void] = []

    func deferQuitIfRunning(_ reply: @escaping () -> Void) -> Bool {
        guard isRunning else { return false }
        pendingQuit = reply
        return true
    }

    var trashProgress: TrashProgress?
    private(set) var trashFailure: (message: String?, request: TrashRemovalRequest)?

    enum Direction: Sendable {
        case undo, redo

        func errorMessage(_ errors: [String]) -> String? {
            guard !errors.isEmpty else { return nil }
            let details = errors.joined(separator: "\n")
            return switch self {
            case .undo: L10n.text("無法完成復原\n%@", details)
            case .redo: L10n.text("無法完成重做\n%@", details)
            }
        }
    }

    typealias CatalogReplay = @MainActor (Direction) -> Void

    private struct Batch {
        var files: [FileReversal]
        var catalog: CatalogReplay?
    }

    @ObservationIgnored private var undoStack: [Batch] = []
    @ObservationIgnored private var redoStack: [Batch] = []
    private(set) var isRunning = false

    func canReplay(_ direction: Direction) -> Bool {
        !(direction == .undo ? undoStack : redoStack).isEmpty
    }

    typealias Operation = @MainActor () async -> Completion

    // A drop must reserve its place before asking an item provider to load URLs.
    func reserve(from origin: FileBrowser) -> (@MainActor (@escaping Operation) -> Void)? {
        guard !isRunning else { return nil }
        isRunning = true
        origin.showOperationMessage(nil)
        var started = false
        return { [self] operation in
            guard !started else { return }
            started = true
            start(operation, from: origin)
        }
    }

    // Archive opens remain available during other operations, including in another tab.
    func enqueue(from origin: FileBrowser, _ operation: @escaping Operation) {
        if let execute = reserve(from: origin) {
            execute(operation)
        } else {
            waitingOperations.append { [self] in start(operation, from: origin) }
        }
    }

    private func start(_ operation: @escaping Operation, from origin: FileBrowser) {
        Task {
            let result = await operation()
            finish(result, from: origin)
        }
    }

    // A completed Finder copy can arrive while a user operation owns the reservation.
    func performWhenAvailable(from origin: FileBrowser, _ operation: @MainActor () async -> Completion?) async {
        guard !Task.isCancelled else { return }
        if isRunning {
            await withCheckedContinuation { continuation in
                waitingOperations.append { continuation.resume() }
            }
        } else {
            isRunning = true
        }
        let result = Task.isCancelled ? nil : await operation()
        finish(result, from: origin)
    }

    private func finish(_ result: Completion?, from origin: FileBrowser) {
        let next = waitingOperations.isEmpty ? nil : waitingOperations.removeFirst()
        isRunning = next != nil
        if case .emptiedTrash(let message, let request) = result {
            trashProgress = nil
            trashFailure = request.map { (message, $0) }
        }
        if case .installed(let source, let applications, _) = result {
            origin.revealAfterInstall(from: source, into: applications)
        }
        if case .extracted(let source, let items, _) = result {
            origin.revealAfterExtraction(from: source, items: items)
        }
        if let result {
            if let deliver { deliver(result) }
            else { origin.receive(result) }
        }
        if let next {
            next()
        } else if !isRunning {
            let reply = pendingQuit
            pendingQuit = nil
            reply?()
        }
    }

    func clearTrashFailure() { trashFailure = nil }

    func perform(updatingCatalog: (() throws -> CatalogReplay)? = nil,
                 _ operation: @escaping @Sendable () throws -> [FileReversal]) async -> String? {
        let result = await Task.detached(priority: .userInitiated) {
            do { return (try operation(), nil as String?) }
            catch let error as LocalFileOperations.Failure { return (error.reversals, error.localizedDescription) }
            catch { return ([], error.localizedDescription) }
        }.value
        let (reversals, error) = result
        if error == nil, let updatingCatalog {
            do { record(reversals, catalog: try updatingCatalog()) }
            catch {
                record(reversals)
                return error.localizedDescription
            }
        } else {
            record(reversals)
        }
        return error
    }

    func record(_ reversals: [FileReversal], catalog: CatalogReplay? = nil) {
        guard !reversals.isEmpty || catalog != nil else { return }
        undoStack.append(Batch(files: reversals, catalog: catalog))
        redoStack.removeAll()
    }

    func replay(_ direction: Direction) async -> String? {
        guard let batch = direction == .undo ? undoStack.popLast() : redoStack.popLast() else { return nil }
        let (remaining, reversed, errors) = await Task.detached(priority: .userInitiated) { [files = batch.files] in
            var remaining = files
            var reversed: [FileReversal] = []
            var errors: [String] = []
            while let step = remaining.last {
                do {
                    reversed.append(try step.reverse())
                    remaining.removeLast()
                } catch let error as FileReversal.MissingItem {
                    errors.append(error.localizedDescription)
                    remaining.removeLast()
                } catch {
                    errors.append("\(step.item.lastPathComponent)（\(error.localizedDescription)）")
                    break
                }
            }
            return (remaining, reversed, errors)
        }.value

        let catalog = remaining.isEmpty ? batch.catalog : nil
        catalog?(direction)
        let pending = Batch(files: remaining, catalog: batch.catalog)
        let inverse = Batch(files: reversed, catalog: catalog)
        switch direction {
        case .undo:
            if !remaining.isEmpty { undoStack.append(pending) }
            if !reversed.isEmpty || catalog != nil { redoStack.append(inverse) }
        case .redo:
            if !remaining.isEmpty { redoStack.append(pending) }
            if !reversed.isEmpty || catalog != nil { undoStack.append(inverse) }
        }
        return direction.errorMessage(errors)
    }
}
