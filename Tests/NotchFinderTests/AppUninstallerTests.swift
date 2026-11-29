import Foundation
import Testing
@testable import NotchFinder

struct AppUninstallerTests {
    @Test func replacingABundleChangesItsIdentity() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        let bundle = root.appending(path: "Test.app")
        try files.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let original = try AppUninstaller.bundleIdentity(at: bundle)
        try files.moveItem(at: bundle, to: root.appending(path: "Moved.app"))
        try files.createDirectory(at: bundle, withIntermediateDirectories: false)
        #expect(try AppUninstaller.bundleIdentity(at: bundle) != original)
    }

    @Test func testCopyCleanupIsIsolatedAndRepeatable() throws {
        let files = FileManager.default
        let suffix = UUID().uuidString
        let root = files.temporaryDirectory.appending(path: "notchfinder-test." + suffix)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let library = root.appending(path: "Library")
        let bundle = root.appending(path: "Notch Finder Test.app")
        let identifier = "local.notchfinder.test." + suffix
        let locations = try AppUninstaller.dataLocations(identifier: identifier, library: library, bundle: bundle)
        let production = try AppUninstaller.dataLocations(identifier: "local.notchfinder.app", library: library, bundle: bundle)
        let history = root.appending(path: "data")
        #expect(locations.contains(history))
        #expect(Set(locations).isDisjoint(with: production))

        let userFile = root.appending(path: "original.txt")
        try Data("original".utf8).write(to: userFile)
        try files.createDirectory(at: history, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: history.appending(path: "link"), withDestinationURL: userFile)
        for location in production {
            try files.createDirectory(at: location, withIntermediateDirectories: true)
        }
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        defaults.set("fixture", forKey: "marker")

        try AppUninstaller.removeData(at: locations, identifier: identifier)
        try AppUninstaller.removeData(at: locations, identifier: identifier)
        #expect(defaults.string(forKey: "marker") == nil)
        #expect(locations.allSatisfy { !files.fileExists(atPath: $0.path) })
        #expect(production.allSatisfy { files.fileExists(atPath: $0.path) })
        #expect(try Data(contentsOf: userFile) == Data("original".utf8))
    }

    @Test func unexpectedBundleCannotSelectDataForRemoval() {
        let library = URL(filePath: "/example/Library")
        let bundle = URL(filePath: "/example/notchfinder-test.fixture/Test.app")
        for identifier in ["com.example.OtherApp", "local.notchfinder.test.other", "../other"] {
            #expect(throws: AppUninstaller.Failure.self) {
                try AppUninstaller.dataLocations(identifier: identifier, library: library, bundle: bundle)
            }
        }
    }

    @Test func confirmationKeepsPipeOpenUntilSessionCloses() throws {
        let input = Pipe()
        let output = Pipe()
        let helper = Process()
        helper.executableURL = URL(filePath: "/bin/cat")
        helper.standardInput = input
        helper.standardOutput = output
        try helper.run()

        var session: AppUninstaller.Session? = AppUninstaller.Session(helper: helper, pipe: input.fileHandleForWriting)
        session?.confirm()
        Thread.sleep(forTimeInterval: 0.08)
        // The helper must stay blocked waiting for EOF while the parent process is still alive.
        #expect(helper.isRunning)

        try session?.pipe.close()
        session = nil
        let received = output.fileHandleForReading.readDataToEndOfFile()
        helper.waitUntilExit()
        #expect(received == AppUninstaller.confirmation)
    }
}
