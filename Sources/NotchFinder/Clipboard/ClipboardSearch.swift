import Foundation

struct ClipboardSearch: Equatable, Sendable {
    struct Matches: Sendable {
        let request: ClipboardSearch
        let rowIDs: Set<ClipboardHistory.Row.ID>
    }

    let query: String
    // Recorded contents are immutable. The current pasteboard row is identified by change count.
    private let rowIDs: [ClipboardHistory.Row.ID]
    private let locale: Locale

    init(query: String, rows: [ClipboardHistory.Row]) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        rowIDs = rows.map(\.id)
        locale = L10n.locale
    }

    func visibleRows(in rows: [ClipboardHistory.Row], using matches: Matches?) -> [ClipboardHistory.Row]? {
        if query.isEmpty || rows.isEmpty { return rows }
        guard let matches, matches.request == self else { return nil }
        return rows.filter { matches.rowIDs.contains($0.id) }
    }

    func run(in rows: [ClipboardHistory.Row]) async throws -> Matches {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            var ids: Set<ClipboardHistory.Row.ID> = []
            for row in rows {
                try Task.checkCancellation()
                if row.contents.matches(query) { ids.insert(row.id) }
            }
            try Task.checkCancellation()
            return Matches(request: self, rowIDs: ids)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
