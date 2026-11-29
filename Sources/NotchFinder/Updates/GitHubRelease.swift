import Foundation

enum GitHubRelease {
    static let repositoryURL = URL(string: "https://github.com/chenghsj/NotchFinder")!

    static func isReleaseDMG(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "github.com" && url.port == nil
            && url.user == nil && url.password == nil
            && url.pathComponents.dropLast(2) == ["/", "chenghsj", "NotchFinder", "releases", "download"]
            && url.pathExtension == "dmg"
    }
}
