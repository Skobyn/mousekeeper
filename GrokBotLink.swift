import Foundation
import Security

/// Grok Bot starts connectors as a command that talks over stdin and stdout. The command is this app's
/// own program with "--mcp", which only passes bytes to the running app through a socket file.
/// No token is involved, so none ends up in the Grok account or the process list. Instead the app
/// checks that Grok Bot started the program at the other end.
@MainActor final class GrokBotLink {
    nonisolated static let flag = "--mcp"
    nonisolated static var defaultPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Mousekeeper/mcp.sock").path
    }
    private nonisolated static let largestMessage = 1 << 20

    private let tools: MCPTools
    private let path: String
    private let allows: (pid_t) -> Bool
    private var listening: DispatchSourceRead?
    private var peers: [ObjectIdentifier: Peer] = [:]

    init(tools: MCPTools, path: String = GrokBotLink.defaultPath, allows: @escaping (pid_t) -> Bool = GrokBotLink.wasStartedByGrokBot) {
        (self.tools, self.path, self.allows) = (tools, path, allows)
    }

    func start() throws {
        let folder = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = socket(AF_UNIX, SOCK_STREAM, 0)
        guard file >= 0 else { throw BrainError(String(cString: strerror(errno))) }
        _ = fcntl(file, F_SETFD, FD_CLOEXEC)
        unlink(path)  // Left over from a crash.
        guard Self.withAddress(path, { bind(file, $0, $1) }) == 0, chmod(path, 0o600) == 0, listen(file, 8) == 0 else {
            let why = String(cString: strerror(errno))
            close(file)
            throw BrainError(why)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: file, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.accept(file) } }
        source.setCancelHandler { close(file) }
        source.resume()
        listening = source
    }

    func stop() {
        guard let listening else { return }
        listening.cancel()
        self.listening = nil
        unlink(path)
        peers.values.forEach { $0.hangUp() }
        peers = [:]
    }

    private func accept(_ file: Int32) {
        let other = Darwin.accept(file, nil, nil)
        guard other >= 0 else { return }
        _ = fcntl(other, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1, pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
        setsockopt(other, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard getsockopt(other, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, allows(pid) else { close(other); return }
        let peer = Peer(other), visit = Visit()
        peers[ObjectIdentifier(peer)] = peer
        Thread.detachNewThread { [weak self] in
            var waiting = Data()
            while let data = readSome(other) {
                waiting += data
                while let end = waiting.firstIndex(of: 10) {
                    let line = Data(waiting[..<end])
                    waiting = Data(waiting[waiting.index(after: end)...])
                    // Each on its own, so stop_task gets through while check_task is waiting.
                    Task { @MainActor in await self?.answer(line, peer, visit) }
                }
                if waiting.count > Self.largestMessage { break }
            }
            peer.end()
            Task { @MainActor in
                self?.peers[ObjectIdentifier(peer)] = nil
                self?.tools.leave(visit)
            }
        }
    }

    private func answer(_ line: Data, _ peer: Peer, _ visit: Visit) async {
        guard listening != nil, line.contains(where: { $0 > 32 }) else { return }
        let reply: [String: Any]?
        if let message = try? JSONSerialization.jsonObject(with: line) { reply = await tools.handle(message, visit: visit) }
        else { reply = MCPTools.failure(NSNull(), -32700, "Not valid JSON.") }
        if let reply, let data = try? JSONSerialization.data(withJSONObject: reply) { peer.send(data + [10]) }
    }

    /// One connection. The reading thread alone closes the file, so its number is never reused under a writer.
    private final class Peer: @unchecked Sendable {
        private let file: Int32
        private let lock = NSLock()
        private let writing = DispatchQueue(label: "mousekeeper.grok-bot")  // A slow reader must not hold up the app.
        private var isOpen = true
        init(_ file: Int32) { self.file = file }

        func send(_ data: Data) { writing.async { if self.lock.withLock({ self.isOpen }) { writeAll(self.file, data) } } }
        /// Makes the reading thread finish.
        func hangUp() { lock.withLock { if isOpen { shutdown(file, SHUT_RDWR) } } }
        func end() {
            hangUp()
            lock.withLock { isOpen = false }
            writing.async { close(self.file) }
        }
    }

    // MARK: Who is asking

    /// Whether the program's parent is signed by Grok Bot's maker. Started from anywhere else, such as
    /// another agent's shell, the command gets nothing and has to use the server and its token.
    /// This stops accidents and casual use, not an attack: a program running as this user can start the
    /// command and then turn itself into Grok Bot, or run its own script inside Grok Bot's program.
    /// Against that, the owner is asked about each new connection before its first task, and
    /// Safe mode and the approvals hold for every caller.
    nonisolated static func wasStartedByGrokBot(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return isGrokBot(pid_t(info.pbi_ppid))
    }

    nonisolated static func isGrokBot(_ pid: pid_t) -> Bool {
        var code: SecCode?, rule: SecRequirement?
        let maker = "anchor apple generic and certificate leaf[subject.OU] = \"DCNK4UB866\""
        guard pid > 1, SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(maker as CFString, [], &rule) == errSecSuccess, let rule else { return false }
        return SecCodeCheckValidity(code, [], rule) == errSecSuccess
    }

    // MARK: The command

    /// Passes messages between Grok Bot and the running app until either side is done.
    nonisolated static func runCommand(path: String = GrokBotLink.defaultPath) -> Never {
        signal(SIGPIPE, SIG_IGN)  // Otherwise a refusal ends this before it can say why.
        func quit(_ why: String) -> Never {
            FileHandle.standardError.write(Data((why + "\n").utf8))
            exit(1)
        }
        let file = socket(AF_UNIX, SOCK_STREAM, 0)
        guard file >= 0, withAddress(path, { connect(file, $0, $1) }) == 0 else {
            quit("Mousekeeper is not taking tasks. Open it, right-click its icon and turn on AI Agents (MCP) > Let Agents Give Tasks.")
        }
        Thread.detachNewThread {
            var heard = false
            while let data = readSome(file) { heard = true; guard writeAll(STDOUT_FILENO, data) else { exit(0) } }
            quit(heard ? "Mousekeeper was closed or stopped taking tasks." : "Mousekeeper refused: this command works only when Grok Bot starts it. Other agents must use the server URL and token.")
        }
        while let data = readSome(STDIN_FILENO) {
            // When this fails the app has hung up, and the thread above says why.
            guard writeAll(file, data) else { sleep(2); exit(1) }
        }
        exit(0)
    }

    private nonisolated static func withAddress(_ path: String, _ use: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8), room = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < room else { errno = ENAMETOOLONG; return -1 }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { use($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

/// What has arrived, waiting for at least one byte. Nil at the end or on an error.
private func readSome(_ file: Int32) -> Data? {
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let count = read(file, &buffer, buffer.count)
        if count > 0 { return Data(buffer[..<count]) }
        if count == 0 || errno != EINTR { return nil }
    }
}

@discardableResult private func writeAll(_ file: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { bytes in
        var sent = 0
        while sent < bytes.count {
            let count = write(file, bytes.baseAddress! + sent, bytes.count - sent)
            if count > 0 { sent += count } else if errno != EINTR { return false }
        }
        return true
    }
}
