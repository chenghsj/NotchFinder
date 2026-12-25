import Foundation

/// One line of JSON sent to the running app. File paths must be absolute.
struct AgentRequest: Codable, Equatable, Sendable {
    var command: AgentCommand
    var paths: [String]?
    var value: String?
}

struct AgentFailure: LocalizedError {
    let errorDescription: String?
    /// Items that were changed before the rest failed.
    let paths: [String]?

    init(_ message: String, paths: [String] = []) {
        errorDescription = message
        self.paths = paths.isEmpty ? nil : paths
    }
}

enum AgentCommand: String, CaseIterable, Codable, Sendable {
    case status, list
    case show, hide, pin, unpin
    case go, recents, tag, back, forward, up, search, view, select, open, preview
    case newTab = "tab-new"
    case selectTab = "tab-select"
    case closeTab = "tab-close"
    case newFolder = "new-folder"
    case rename, duplicate, copy, move, trash, compress
    case addTag = "tag-add"
    case removeTag = "tag-remove"
    case undo, redo

    enum Arguments {
        case none
        case value(String, optional: Bool = false)
        case path(String, optional: Bool = false)
        case paths(optional: Bool = false)
        case pathThenValue(String)
        case valueThenPaths(String)
        /// The last path is the destination folder, as in `cp`.
        case pathsThenFolder

        var usage: String {
            switch self {
            case .none: ""
            case .value(let name, let optional), .path(let name, let optional): optional ? "[\(name)]" : name
            case .paths(let optional): optional ? "[PATH...]" : "PATH..."
            case .pathThenValue(let name): "PATH \(name)"
            case .valueThenPaths(let name): "\(name) PATH..."
            case .pathsThenFolder: "PATH... FOLDER"
            }
        }
    }

    var arguments: Arguments {
        switch self {
        case .status, .show, .hide, .pin, .unpin, .recents, .back, .forward, .up, .undo, .redo: .none
        case .list: .value("LIMIT", optional: true)
        case .go: .path("FOLDER")
        case .tag: .value("NAME")
        case .search: .value("TEXT", optional: true)
        case .view: .value("icons|list|columns|gallery")
        case .select, .duplicate, .trash, .compress: .paths()
        case .open, .preview: .paths(optional: true)
        case .newTab: .path("FOLDER", optional: true)
        case .selectTab, .closeTab: .value("NUMBER")
        case .newFolder: .path("PATH")
        case .rename: .pathThenValue("NAME")
        case .copy, .move: .pathsThenFolder
        case .addTag, .removeTag: .valueThenPaths("NAME")
        }
    }

    var summary: String {
        switch self {
        case .status: "Show the panel, tabs, location, selection, and undo state"
        case .list: "List the items in the current view (200 by default)"
        case .show: "Open the panel without taking keyboard focus"
        case .hide: "Close the panel"
        case .pin: "Open the panel and keep it open"
        case .unpin: "Let the panel close by itself again"
        case .go: "Browse a folder in the current tab"
        case .recents: "Browse recent items"
        case .tag: "Browse items with a Finder tag"
        case .back: "Go back in the current tab"
        case .forward: "Go forward in the current tab"
        case .up: "Go to the enclosing folder"
        case .search: "Filter the current view, or clear the filter"
        case .view: "Change how the current location is displayed"
        case .select: "Browse to items in one folder and select them"
        case .open: "Open items, or the selection. Extracts archives as a double-click does"
        case .preview: "Open the panel and preview items, or the selection, with Quick Look"
        case .newTab: "Open a tab"
        case .selectTab: "Switch to a tab by its number in status"
        case .closeTab: "Close a tab by its number in status"
        case .newFolder: "Create a folder at a path"
        case .rename: "Rename an item"
        case .duplicate: "Duplicate items in place"
        case .copy: "Copy items into a folder, keeping both if a name is taken"
        case .move: "Move items into a folder. Never replaces an existing item"
        case .trash: "Move items to the Trash"
        case .compress: "Compress items from one folder into a ZIP archive"
        case .addTag: "Add a Finder tag to items"
        case .removeTag: "Remove a Finder tag from items"
        case .undo: "Undo the latest file operation in the app, including the user's own"
        case .redo: "Redo the latest undone file operation"
        }
    }

    func request(_ words: [String], relativeTo directory: URL) throws -> AgentRequest {
        func path(_ word: String) throws -> String {
            guard !word.isEmpty else { throw AgentFailure("Empty path") }
            return URL(filePath: word, relativeTo: directory).standardizedFileURL.path
        }
        let usage = AgentFailure("Usage: \(rawValue) \(arguments.usage)".trimmingCharacters(in: .whitespaces))
        var request = AgentRequest(command: self)
        switch arguments {
        case .none:
            guard words.isEmpty else { throw usage }
        case .value(_, let optional):
            guard words.count == 1 || (optional && words.isEmpty) else { throw usage }
            request.value = words.first
        case .path(_, let optional):
            guard words.count == 1 || (optional && words.isEmpty) else { throw usage }
            request.paths = try words.map(path)
        case .paths(let optional):
            guard optional || !words.isEmpty else { throw usage }
            request.paths = try words.map(path)
        case .pathThenValue:
            guard words.count == 2 else { throw usage }
            request.paths = [try path(words[0])]
            request.value = words[1]
        case .valueThenPaths:
            guard words.count >= 2 else { throw usage }
            request.value = words[0]
            request.paths = try words.dropFirst().map(path)
        case .pathsThenFolder:
            guard words.count >= 2 else { throw usage }
            request.paths = try words.map(path)
        }
        return request
    }
}
