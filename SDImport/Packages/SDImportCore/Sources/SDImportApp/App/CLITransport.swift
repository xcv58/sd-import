#if SDIMPORT_MAC_APP_STORE
import AppKit
import Darwin
import SDImportCore
import Security

/// One request per connection. The command-line process never boots AppModel,
/// opens a database, resolves a media bookmark, or starts StoreKit.
enum CLITransport {
    private static let requestLimit = 1024
    private static let requestTerminator: UInt8 = 0x0A

    enum Failure: String, Error {
        case unavailable, timeout
        case hostMismatch = "host_mismatch"
        case invalidRequest = "invalid_request"
        case untrustedPeer = "untrusted_peer"
        case transportError = "transport_error"
    }

    static func json(_ fields: [String: Any]) -> Data {
        var message = fields
        message["version"] = 1
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]),
              data.count <= 65536 else { return Data(#"{"version":1,"error":"encoding_failed"}"#.utf8) }
        return data
    }

    static func helpCommand(executableURL: URL) -> String {
        let path = executableURL.path.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(path)' --cli help"
    }

    @MainActor static func run(_ arguments: [String]) async {
        let result = await output(for: arguments, isTerminal: isatty(STDOUT_FILENO) == 1)
        FileHandle.standardOutput.write(result.data)
        exit(result.exitCode)
    }

    @MainActor static func output(for arguments: [String], isTerminal: Bool) async -> (data: Data, exitCode: Int32) {
        // Formatting belongs to the client. The host always sees the original
        // command grammar and sends a compact, size-limited response.
        var pretty = isTerminal
        let response: Data
        do {
            var command = arguments
            let formats = ["--pretty", "--compact"]
            if let index = command.firstIndex(where: formats.contains) {
                guard index == 0 || index == command.count - 1 else { throw Failure.invalidRequest }
                pretty = command.remove(at: index) == "--pretty"
                guard !command.contains(where: formats.contains) else { throw Failure.invalidRequest }
            }
            if command == ["help"] || command == ["--help"] || command.isEmpty {
                response = json([
                    "usage": "SD Card Import --cli <command> [--pretty|--compact]",
                    "settings": "Settings > Advanced > Command-Line Access",
                    "output": "Indented JSON in Terminal, compact JSON in pipes and files.",
                    "readOnly": CLICommand.allCases.filter { !$0.requiresFullAccess }.map(\.usage),
                    "full": CLICommand.allCases.filter(\.requiresFullAccess).map(\.usage)
                ])
            } else {
                guard CLICommand.parse(command) != nil else { throw Failure.invalidRequest }
                response = try await send(command)
            }
        } catch {
            response = json(["error": (error as? Failure ?? .transportError).rawValue])
        }
        let result = try? JSONSerialization.jsonObject(with: response) as? [String: Any]
        guard let result else { return (response + Data([10]), 1) }
        var data = response
        if pretty, let indented = try? JSONSerialization.data(
            withJSONObject: result, options: [.prettyPrinted, .sortedKeys]
        ) {
            data = indented
        }
        data.append(10)
        guard let error = result["error"] as? String else { return (data, 0) }
        return (data, error == "invalid_request" ? 2 : 1)
    }

    static func encodeRequest(_ arguments: [String]) throws -> Data {
        var request = try JSONEncoder().encode(arguments)
        guard request.count <= requestLimit else { throw Failure.invalidRequest }
        // Compact JSON escapes embedded newlines. A final LF is also valid
        // trailing whitespace for older hosts that read through EOF.
        request.append(requestTerminator)
        return request
    }

    @MainActor static func send(_ arguments: [String]) async throws -> Data {
        guard ImportCLI.savedMode != .off else { return json(["error": "disabled"]) }
        let request = try encodeRequest(arguments)
        do {
            return try await Task.detached { try exchange(request) }.value
        } catch Failure.unavailable {
#if DEBUG
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { throw Failure.unavailable }
#endif
            // Let Launch Services coalesce concurrent starts. Only connect
            // to the signed host and never retry after sending a request.
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.arguments = ["--cli-host"]
            configuration.activates = false
            let host = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
            guard host.bundleURL?.resolvingSymlinksInPath() == Bundle.main.bundleURL.resolvingSymlinksInPath() else {
                throw Failure.hostMismatch
            }
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(100))
                do {
                    return try await Task.detached { try exchange(request) }.value
                } catch Failure.unavailable { continue }
            }
            throw Failure.timeout
        }
    }

    private static func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t, String) throws -> T) throws -> T {
        guard let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppDistribution.appGroupIdentifier
        ) else { throw Failure.transportError }
        var endpoint = "cli1"
#if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            endpoint = "test-\(getpid())"
        }
#endif
        let path = group.appendingPathComponent(endpoint).path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let length = socklen_t(address.sun_len)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.transportError }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, length, path) }
        }
    }

    /// Only the lock owner may remove a stale endpoint. Keep the descriptor
    /// for this GUI's lifetime, including while access is temporarily off.
    static func listen() throws -> DispatchSourceRead {
        try withAddress { address, length, path in
            let lock = open(path + ".lock", O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard lock >= 0 else { throw Failure.unavailable }
            let listener = socket(AF_UNIX, SOCK_STREAM, 0)
            guard listener >= 0 else { close(lock); throw Failure.transportError }
            var info = stat()
            if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK { unlink(path) }
            guard bind(listener, address, length) == 0, chmod(path, 0o600) == 0, Darwin.listen(listener, 8) == 0 else {
                close(listener)
                close(lock)
                throw Failure.transportError
            }
            guard fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else {
                close(listener)
                close(lock)
                throw Failure.transportError
            }
            // Bound concurrent clients and keep all socket I/O off the GUI thread.
            let slots = DispatchSemaphore(value: 8)
            let queue = DispatchQueue(label: "media.jenny.sdimport.cli.accept", qos: .userInitiated)
            let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
            source.setCancelHandler {
                unlink(path)
                close(listener)
                close(lock)
            }
            source.setEventHandler {
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { return }
                guard slots.wait(timeout: .now()) == .success else { close(fd); return }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        guard fcntl(fd, F_SETFL, 0) == 0 else { throw Failure.transportError }
                        try authenticate(fd, timeout: 3)
                        let data = try readMessage(fd, limit: requestLimit, timeout: 3, terminator: requestTerminator)
                        let arguments = try JSONDecoder().decode([String].self, from: data)
                        Task.detached(priority: .userInitiated) {
                            defer { close(fd); slots.signal() }
                            let reply = await ImportCLI.shared.handle(arguments)
                            try? writeMessage(reply, to: fd)
                        }
                    } catch {
                        close(fd)
                        slots.signal()
                    }
                }
            }
            source.activate()
            return source
        }
    }

    static func withConnection<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.transportError }
        defer { close(fd) }
        try withAddress { address, length, _ in
            guard connect(fd, address, length) == 0 else {
                throw errno == ENOENT || errno == ECONNREFUSED ? Failure.unavailable : Failure.transportError
            }
        }
        // Only a failed connect allows retry. Never replay a sent mutation.
        try authenticate(fd, timeout: 30)
        return try body(fd)
    }

    private static func exchange(_ request: Data) throws -> Data {
        try withConnection { fd in
            try writeMessage(request, to: fd)
            // Older hosts still need EOF. A newer host may have already
            // replied and closed, so always check for its response.
            shutdown(fd, SHUT_WR)
            return try readMessage(fd, limit: 65536, timeout: 30)
        }
    }

    private static func authenticate(_ fd: Int32, timeout: Int) throws {
        var seconds = timeval(tv_sec: timeout, tv_usec: 0)
        var on: Int32 = 1
        let length = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &seconds, length) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &seconds, length) == 0 else { throw Failure.transportError }

        var token = audit_token_t()
        var size = socklen_t(MemoryLayout.size(ofValue: token))
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout.size(ofValue: token) else { throw Failure.untrustedPeer }
        let attributes = [kSecGuestAttributeAudit: Data(bytes: &token, count: Int(size))] as CFDictionary
        var peer: SecCode?
        var own: SecCode?
        var identity: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &identity) == errSecSuccess, let identity,
              SecCodeCopyDesignatedRequirement(identity, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess, let peer,
              SecCodeCheckValidity(peer, [], requirement) == errSecSuccess else { throw Failure.untrustedPeer }
    }

    private static func readMessage(_ fd: Int32, limit: Int, timeout: Int, terminator: UInt8? = nil) throws -> Data {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break } // Replies and requests from older clients.
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw errno == EAGAIN ? Failure.timeout : Failure.transportError }
            let chunk = buffer.prefix(count)
            if let terminator, let end = chunk.firstIndex(of: terminator) {
                // One request per connection. Reject trailing bytes in this
                // read and dispatch without waiting for the client's EOF.
                guard end == count - 1, data.count + end <= limit else { throw Failure.invalidRequest }
                data.append(contentsOf: chunk.prefix(end))
                break
            }
            guard data.count + count <= limit else { throw Failure.invalidRequest }
            data.append(contentsOf: chunk)
        }
        guard !data.isEmpty else { throw Failure.transportError }
        return data
    }

    private static func writeMessage(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = write(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.transportError }
                sent += count
            }
        }
    }
}
#endif
