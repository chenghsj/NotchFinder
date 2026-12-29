import Foundation

/// `NotchFinder agent COMMAND …` forwards one command to the running app and prints its JSON response.
enum AgentCLI {
    static let argument = "agent"

    static func run(_ words: [String]) -> Int32 {
        guard let name = words.first, !["help", "--help", "-h"].contains(name) else {
            print(help)
            return 0
        }
        do {
            guard let command = AgentCommand(rawValue: name) else {
                throw AgentFailure("Unknown command: \(name). Run \"agent help\" for the list")
            }
            let directory = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
            let request = try command.request(Array(words.dropFirst()), relativeTo: directory)
            let data = try send(request, to: AgentSocket.defaultURL())
            print(String(decoding: data, as: UTF8.self))
            return try JSONDecoder.agent.decode(AgentResponse.self, from: data).ok ? 0 : 1
        } catch {
            print(String(decoding: AgentResponse.failure(error.localizedDescription).encoded(), as: UTF8.self))
            return 2
        }
    }

    static func send(_ request: AgentRequest, to url: URL) throws -> Data {
        let descriptor: Int32
        do { descriptor = try AgentSocket.connect(to: url) }
        catch let error as POSIXError where error.code == .ENOENT || error.code == .ECONNREFUSED {
            throw AgentFailure("Notch Finder is not accepting agent commands. "
                + "Ask the user to open it and turn on Settings > Permissions > Allow Agent Control")
        }
        defer { close(descriptor) }
        try AgentSocket.writeLine(JSONEncoder().encode(request), to: descriptor)
        // File operations can take minutes, so there is no read timeout.
        let response = try AgentSocket.readLine(from: descriptor)
        guard !response.isEmpty else { throw AgentFailure("Notch Finder closed the connection without responding") }
        return response
    }

    static var help: String {
        let rows = AgentCommand.allCases.map { ("\($0.rawValue) \($0.arguments.usage)", $0.summary) }
        let width = rows.map(\.0.count).max() ?? 0
        let commands = rows.map { "  \($0.padding(toLength: width, withPad: " ", startingAt: 0))  \($1)" }
        return """
        Control the running Notch Finder app.

        Usage: NotchFinder agent COMMAND [ARGUMENTS]

        \(commands.joined(separator: "\n"))

        Relative paths start at the current directory. Each command prints one line of JSON.
        "ok" is false and "error" explains why when a command fails. The exit status is 0 on
        success, 1 if the app rejected the command, and 2 if it could not be sent.

        The app asks the user before the first command after each launch. That command waits
        for the answer.

        File operations print the resulting "paths" and can be undone. If only some items fail,
        "ok" is false and "paths" lists the items that were changed. Permanent deletion and
        clipboard contents are not available.
        """
    }
}

extension JSONDecoder {
    static var agent: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
