import Darwin
import Foundation

/// A Unix domain socket in the app's private data folder. It is never reachable from the network.
/// Each connection carries one JSON request line and one JSON response line.
enum AgentSocket {
    static let maxRequestBytes = 1024 * 1024

    static func defaultURL() throws -> URL {
        // The command may be run through a symbolic link in PATH, which hides the bundle around it.
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath(),
              let bundle = Bundle(url: executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()),
              let identifier = bundle.bundleIdentifier else {
            throw AgentFailure("Run the agent command from inside NotchFinder.app")
        }
        let data = try AppUninstaller.dataLocations(identifier: identifier, library: .libraryDirectory,
                                                    bundle: bundle.bundleURL)[0]
        return data.appending(path: "agent.sock", directoryHint: .notDirectory)
    }

    static func open() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw posixError() }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        ignoreBrokenPipe(descriptor)
        return descriptor
    }

    static func ignoreBrokenPipe(_ descriptor: Int32) {
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
    }

    static func withAddress<Result>(_ url: URL, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) throws -> Result {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(url.path.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    static func connect(to url: URL) throws -> Int32 {
        let descriptor = try open()
        guard try withAddress(url, { Darwin.connect(descriptor, $0, $1) }) == 0 else {
            let error = posixError()
            close(descriptor)
            throw error
        }
        return descriptor
    }

    /// Reads through the first newline or the end of the stream.
    static func readLine(from descriptor: Int32, limit: Int = .max) throws -> Data {
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            guard count > 0 else { return line }
            if let end = buffer[..<count].firstIndex(of: 0x0A) {
                line.append(contentsOf: buffer[..<end])
                return line
            }
            line.append(contentsOf: buffer[..<count])
            guard line.count <= limit else { throw POSIXError(.EMSGSIZE) }
        }
    }

    static func writeLine(_ data: Data, to descriptor: Int32) throws {
        try (data + [0x0A]).withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw posixError() }
                offset += count
            }
        }
    }

    static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

@MainActor
final class AgentServer {
    typealias Handler = @MainActor @Sendable (Data) async -> Data

    private let url: URL
    private let handler: Handler
    private var source: DispatchSourceRead?

    init(url: URL, handler: @escaping Handler) {
        self.url = url
        self.handler = handler
    }

    func start() throws {
        guard source == nil else { return }
        if let other = try? AgentSocket.connect(to: url) {
            close(other)
            throw POSIXError(.EADDRINUSE)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // A crash can leave a socket behind. Anything else at this path is not ours to remove.
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK else { throw POSIXError(.EEXIST) }
            unlink(url.path)
        }

        let descriptor = try AgentSocket.open()
        // Restrict the socket before listening. Connections are refused until then.
        guard try AgentSocket.withAddress(url, { bind(descriptor, $0, $1) }) == 0,
              chmod(url.path, 0o600) == 0,
              fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              listen(descriptor, 16) == 0 else {
            let error = AgentSocket.posixError()
            close(descriptor)
            throw error
        }
        source = Self.acceptConnections(on: descriptor, handler)
    }

    func stop() {
        guard let source else { return }
        self.source = nil
        source.cancel()
        unlink(url.path)
    }

    // Dispatch runs these handlers off the main actor, so they must not inherit its isolation.
    private nonisolated static func acceptConnections(on descriptor: Int32, _ handler: @escaping Handler) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            DispatchQueue.global(qos: .userInitiated).async { serve(client, handler) }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private nonisolated static func serve(_ client: Int32, _ handler: @escaping Handler) {
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        AgentSocket.ignoreBrokenPipe(client)
        // Accepted sockets inherit the listener's nonblocking mode.
        _ = fcntl(client, F_SETFL, 0)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)

        var user = uid_t(), group = gid_t()
        guard getpeereid(client, &user, &group) == 0, user == geteuid(),
              let request = try? AgentSocket.readLine(from: client, limit: AgentSocket.maxRequestBytes) else {
            close(client)
            return
        }
        Task {
            let response = await handler(request)
            DispatchQueue.global(qos: .userInitiated).async {
                try? AgentSocket.writeLine(response, to: client)
                close(client)
            }
        }
    }
}
