import AppKit
import Testing
@testable import NotchFinder

extension AppKitTests.AgentTests {
    @Test func commandLineBecomesARequestWithAbsolutePaths() throws {
        let directory = URL(filePath: "/tmp/work", directoryHint: .isDirectory)
        func request(_ command: AgentCommand, _ words: String...) throws -> AgentRequest {
            try command.request(words, relativeTo: directory)
        }
        #expect(try request(.status) == AgentRequest(command: .status))
        #expect(try request(.go, "../other") == AgentRequest(command: .go, paths: ["/tmp/other"]))
        #expect(try request(.newTab) == AgentRequest(command: .newTab, paths: []))
        #expect(try request(.rename, "a b.txt", "c.txt")
            == AgentRequest(command: .rename, paths: ["/tmp/work/a b.txt"], value: "c.txt"))
        #expect(try request(.move, "a", "/b", ".")
            == AgentRequest(command: .move, paths: ["/tmp/work/a", "/b", "/tmp/work"]))
        #expect(try request(.addTag, "Red", "a") == AgentRequest(command: .addTag, paths: ["/tmp/work/a"], value: "Red"))

        #expect(throws: AgentFailure.self) { try request(.status, "extra") }
        #expect(throws: AgentFailure.self) { try request(.trash) }
        #expect(throws: AgentFailure.self) { try request(.trash, "") }
        #expect(throws: AgentFailure.self) { try request(.move, "a") }
        for command in AgentCommand.allCases { #expect(AgentCLI.help.contains("  \(command.rawValue) ")) }
    }

    @Test func browsingCommandsDriveTheActiveTabWhileThePanelIsHidden() async throws {
        try await withCommands { commands, controller, root in
            let folder = root.appending(path: "Folder", directoryHint: .isDirectory)
            try Data([1]).write(to: folder.appending(path: "a.txt"))
            try Data([1, 2]).write(to: folder.appending(path: "b.txt"))

            var status = try #require(try await commands.run(AgentRequest(command: .go, paths: [folder.path])).status)
            #expect(status.location == .init(type: "folder", path: folder.path))
            #expect(!status.isPanelVisible)

            let listing = try #require(try await commands.run(AgentRequest(command: .list)).listing)
            #expect(listing.items.map(\.name) == ["a.txt", "b.txt"])
            #expect(listing.items.map(\.size) == [1, 2])
            let limited = try #require(try await commands.run(AgentRequest(command: .list, value: "1")).listing)
            #expect(limited.items.count == 1 && limited.total == 2)

            for view in ["icons", "columns", "gallery", "list"] {
                status = try #require(try await commands.run(AgentRequest(command: .view, value: view)).status)
                #expect(status.view == view)
                // Selecting also leaves another folder and clears its search.
                _ = try await commands.run(AgentRequest(command: .go, paths: [root.path]))
                _ = try await commands.run(AgentRequest(command: .search, value: "nothing"))
                _ = try await commands.run(AgentRequest(command: .go, paths: [folder.path]))
                let target = folder.appending(path: "b.txt")
                for _ in 0..<2 {
                    status = try #require(try await commands.run(AgentRequest(command: .select, paths: [target.path])).status)
                    // File reads can report /private/var for /var.
                    let selected = status.selection.map { FileBrowser.canonicalSelectionPath(URL(filePath: $0)) }
                    #expect(selected == [FileBrowser.canonicalSelectionPath(target)] && status.search.isEmpty)
                }
            }

            _ = try await commands.run(AgentRequest(command: .search, value: "a.t"))
            #expect(try await commands.run(AgentRequest(command: .list)).listing?.items.map(\.name) == ["a.txt"])
            status = try #require(try await commands.run(AgentRequest(command: .search)).status)
            #expect(status.search.isEmpty && !controller.browser.search.isVisible)

            _ = try await commands.run(AgentRequest(command: .up))
            #expect(controller.browser.directory.path == root.path)
            _ = try await commands.run(AgentRequest(command: .back))
            #expect(controller.browser.directory.path == folder.path)

            status = try #require(try await commands.run(AgentRequest(command: .newTab, paths: [root.path])).status)
            #expect(status.tabs.map(\.isActive) == [false, true])
            status = try #require(try await commands.run(AgentRequest(command: .selectTab, value: "1")).status)
            #expect(status.location.path == folder.path)
            status = try #require(try await commands.run(AgentRequest(command: .closeTab, value: "2")).status)
            #expect(status.tabs.count == 1)
            await #expect(throws: AgentFailure.self) { try await commands.run(AgentRequest(command: .closeTab, value: "1")) }
            await #expect(throws: AgentFailure.self) { try await commands.run(AgentRequest(command: .selectTab, value: "0")) }
        }
    }

    @Test func fileCommandsReportResultsAndShareTheUndoHistory() async throws {
        try await withCommands { commands, controller, root in
            let folder = root.appending(path: "Folder", directoryHint: .isDirectory)
            let source = root.appending(path: "a.txt")
            try Data([1]).write(to: source)

            let moved = try await commands.run(AgentRequest(command: .move, paths: [source.path, folder.path]))
            let destination = folder.appending(path: "a.txt")
            #expect(moved.paths == [destination.path])
            #expect(!FileManager.default.fileExists(atPath: source.path))

            // The history is ready for the next command as soon as this one returns.
            #expect(!controller.browser.isUpdatingFiles && controller.browser.fileHistory.canReplay(.undo))
            _ = try await commands.run(AgentRequest(command: .undo))
            #expect(FileManager.default.fileExists(atPath: source.path))
            _ = try await commands.run(AgentRequest(command: .redo))
            #expect(FileManager.default.fileExists(atPath: destination.path))

            // An existing item is never replaced.
            try Data([2]).write(to: source)
            await #expect(throws: AgentFailure.self) {
                try await commands.run(AgentRequest(command: .move, paths: [source.path, folder.path]))
            }
            #expect(try Data(contentsOf: destination) == Data([1]) && Data(contentsOf: source) == Data([2]))

            // Items moved before another one failed are reported with the error.
            let other = root.appending(path: "b.txt")
            try Data([3]).write(to: other)
            let mixed = AgentRequest(command: .move, paths: [other.path, source.path, folder.path])
            let partial = try JSONDecoder.agent.decode(AgentResponse.self, from: await commands.respond(to: JSONEncoder().encode(mixed)))
            #expect(!partial.ok && partial.error?.contains("a.txt") == true)
            #expect(partial.paths == [folder.appending(path: "b.txt").path])
            #expect(FileManager.default.fileExists(atPath: source.path) && !FileManager.default.fileExists(atPath: other.path))

            let created = try await commands.run(AgentRequest(command: .newFolder, paths: [root.appending(path: "New").path]))
            #expect(created.paths == [root.appending(path: "New").path])
        }
    }

    @Test func showingThePanelLeavesTheKeyboardWithTheUser() async throws {
        try await withCommands { commands, controller, _ in
            let app = NSApplication.shared
            let existing = Set(app.windows.map(ObjectIdentifier.init))
            controller.start()
            defer {
                controller.hidePanel()
                controller.stop()
            }
            #expect(try await commands.run(AgentRequest(command: .show)).status?.isPanelVisible == true)
            let panel = try #require(app.windows.first { $0.isVisible && !existing.contains(ObjectIdentifier($0)) })
            #expect(!panel.isKeyWindow)
            #expect(try await commands.run(AgentRequest(command: .hide)).status?.isPanelVisible == false)

            // The user's own way of opening the panel still accepts typing at once.
            controller.showPanel()
            #expect(panel.isKeyWindow)
        }
    }

    @Test func invalidRequestsAreRejectedWithoutSideEffects() async throws {
        try await withCommands { commands, controller, root in
            func response(_ json: String) async throws -> AgentResponse {
                try JSONDecoder.agent.decode(AgentResponse.self, from: await commands.respond(to: Data(json.utf8)))
            }
            for json in ["", "[]", #"{"command":"empty-trash"}"#, #"{"command":"trash"}"#, #"{"command":"go","paths":["relative"]}"#,
                         #"{"command":"trash","paths":["/nonexistent-item"]}"#] {
                let result = try await response(json)
                #expect(!result.ok && result.error?.isEmpty == false)
            }
            #expect(try await response(#"{"command":"status"}"#).ok)

            // Copying into the Trash would bypass its Put Back records.
            let source = root.appending(path: "a.txt")
            try Data().write(to: source)
            let trash = try #require(controller.browser.sidebar.trashDirectory)
            #expect(controller.browser.isInTrash(trash) && !controller.browser.isInTrash(root))
            await #expect(throws: AgentFailure.self) {
                try await commands.run(AgentRequest(command: .copy, paths: [source.path, trash.path]))
            }

            controller.browser.beginEditing(.createFolder)
            await #expect(throws: AgentFailure.self) { try await commands.run(AgentRequest(command: .go, paths: ["/"])) }
            #expect(controller.browser.editing == .createFolder)
        }
    }

    @Test func savedPreferenceNeedsConfirmationAfterEachLaunch() async throws {
        let identifier = "local.notchfinder.agent-tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        var questions = 0
        func launch(answer: Bool) -> (NotchSettings, AgentConsent) {
            let settings = NotchSettings(defaults: defaults)
            return (settings, AgentConsent(settings: settings) {
                questions += 1
                await Task.yield()
                return answer
            })
        }

        var (settings, consent) = launch(answer: true)
        #expect(await !consent.isGranted() && questions == 0)
        // Turning the setting on in the app is already an answer.
        settings.allowsAgentAccess = true
        #expect(await consent.isGranted() && questions == 0)
        settings.allowsAgentAccess = false
        #expect(await !consent.isGranted())

        // Another program can write the preference, which must not be enough.
        defaults.set(true, forKey: "allowsAgentAccess")
        (settings, consent) = launch(answer: true)
        #expect(settings.allowsAgentAccess && !settings.isAgentAccessConfirmed)
        // Commands that arrive together share one question.
        let answers = [consent, consent].map { shared in Task { await shared.isGranted() } }
        for answer in answers { #expect(await answer.value) }
        #expect(questions == 1)
        #expect(await consent.isGranted() && questions == 1)

        (settings, consent) = launch(answer: false)
        #expect(await !consent.isGranted() && questions == 2)
        #expect(!settings.allowsAgentAccess && !defaults.bool(forKey: "allowsAgentAccess"))
        #expect(await !consent.isGranted() && questions == 2)

        #expect(AgentConsent.isTestCopy("local.notchfinder.test.a1B2c3D4"))
        #expect(!AgentConsent.isTestCopy("local.notchfinder.app") && !AgentConsent.isTestCopy(nil))
    }

    @Test func socketIsPrivateAndServesOneOwner() async throws {
        // Unix socket paths are limited to 103 bytes.
        let directory = FileManager.default.temporaryDirectory.appending(path: "nf-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "agent.sock")
        let request = AgentRequest(command: .go, paths: ["/" + String(repeating: "長", count: 60_000)])
        func send() async throws -> Data {
            try await Task.detached { try AgentCLI.send(request, to: url) }.value
        }
        await #expect(throws: AgentFailure.self) { try await send() }

        let server = AgentServer(url: url) { $0 }
        try server.start()
        #expect(try JSONDecoder().decode(AgentRequest.self, from: await send()) == request)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(throws: POSIXError.self) { try AgentServer(url: url) { $0 }.start() }
        #expect(try await !send().isEmpty)

        server.stop()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        await #expect(throws: AgentFailure.self) { try await send() }

        // Only a leftover socket may be replaced.
        try Data([1]).write(to: url)
        #expect(throws: POSIXError.self) { try AgentServer(url: url) { $0 }.start() }
        #expect(try Data(contentsOf: url) == Data([1]))
    }

    private func withCommands(_ body: (AgentCommands, NotchController, URL) async throws -> Void) async throws {
        let identifier = "local.notchfinder.agent-tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        let root = FileManager.default.temporaryDirectory.standardizedFileURL
            .appending(path: identifier, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "Folder"), withIntermediateDirectories: true)
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: identifier)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = NotchSettings(defaults: defaults)
        settings.startupFolder = .custom
        settings.customFolder = root.path
        settings.hoverEnabled = false
        let clipboard = ClipboardHistory(pasteboard: board, defaults: defaults, storageURL: root.appending(path: ".history.plist"))
        let controller = NotchController(settings: settings, shortcuts: PanelShortcuts(defaults: defaults), clipboardHistory: clipboard)
        try await body(AgentCommands(controller: controller, settings: settings), controller, root)
    }
}
