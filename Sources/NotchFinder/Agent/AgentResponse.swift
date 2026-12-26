import Foundation

struct AgentResponse: Codable, Equatable, Sendable {
    struct Location: Codable, Equatable, Sendable {
        /// "folder", "recents", or "tag".
        let type: String
        var path: String?
        var name: String?
    }

    struct Tab: Codable, Equatable, Sendable {
        let number: Int
        let isActive: Bool
        let location: Location
    }

    struct Status: Codable, Equatable, Sendable {
        let isPanelVisible: Bool
        let isPinned: Bool
        let showsClipboard: Bool
        let location: Location
        let view: String
        let search: String
        let selection: [String]
        let tabs: [Tab]
        let isBusy: Bool
        let canUndo: Bool
        let canRedo: Bool
    }

    struct Item: Codable, Equatable, Sendable {
        let path: String
        let name: String
        let isFolder: Bool
        let size: Int64?
        let modified: Date?
        let tags: [String]
    }

    struct Listing: Codable, Equatable, Sendable {
        let location: Location
        let total: Int
        let items: [Item]
    }

    var ok = true
    var error: String?
    var status: Status?
    var listing: Listing?
    /// Where the items ended up after a file operation. With an error, only the items that were changed.
    var paths: [String]?

    static func failure(_ message: String, paths: [String]? = nil) -> Self { Self(ok: false, error: message, paths: paths) }

    func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        // Every field is a plain value that JSON can represent.
        return (try? encoder.encode(self)) ?? Data(#"{"ok":false,"error":"Could not encode the response"}"#.utf8)
    }
}
