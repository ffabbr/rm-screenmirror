import CryptoKit
import Foundation

/// Deploys and launches the capture agent on the tablet over SSH.
///
/// SSH is used only for control. The pixels come back over a plain TCP socket
/// on the USB link, because the tablet's 1 GHz core cannot encrypt a video
/// stream anywhere near fast enough.
///
/// Nothing is installed: the agent is written to /tmp, which is a tmpfs, so it
/// vanishes when the tablet reboots.
///
/// Immutable after construction, so it is safe to use from the background task
/// that performs the (blocking) SSH work.
final class DeviceConnection: @unchecked Sendable {
    static let host = "10.11.99.1"
    static let port: UInt16 = 9876
    static let remotePath = "/tmp/rm-agent"

    enum ConnectionError: LocalizedError {
        case agentResourceMissing
        case sshFailed(status: Int32, output: String)
        case authenticationFailed

        var errorDescription: String? {
            switch self {
            case .agentResourceMissing:
                return "The bundled rm-agent binary is missing. Run ./build.sh."
            case .authenticationFailed:
                return """
                    Could not authenticate to the reMarkable over SSH.
                    Add your key with ssh-copy-id, or check the root password under
                    Settings → General → Help → About → Copyright and licenses.
                    """
            case .sshFailed(let status, let output):
                return "SSH command failed (exit \(status)): \(output)"
            }
        }
    }

    /// A running agent. Killing this tears the agent down on the tablet.
    ///
    /// Created on a background task and then handed to the main actor.
    /// Foundation's Process and Pipe are safe for the small set of operations
    /// used here, and `terminate()` guards on `isRunning`.
    final class AgentProcess: @unchecked Sendable {
        private let process: Process
        /// Held open deliberately: the agent watches stdin and exits when this
        /// pipe closes, so the tablet is never left with a stray process.
        private let stdin: Pipe
        private let log: Pipe

        init(process: Process, stdin: Pipe, log: Pipe) {
            self.process = process
            self.stdin = stdin
            self.log = log
        }

        func terminate() {
            log.fileHandleForReading.readabilityHandler = nil
            guard process.isRunning else { return }
            try? stdin.fileHandleForWriting.close()
            process.terminate()
        }
    }

    private let identityFile: String?

    init() {
        // Prefer a key the user already has; fall back to whatever ssh's own
        // defaults turn up.
        let candidate = NSString(string: "~/.ssh/remarkable").expandingTildeInPath
        identityFile = FileManager.default.fileExists(atPath: candidate) ? candidate : nil
    }

    /// Flags dropbear on the tablet needs from a current OpenSSH client. The
    /// tablet still offers an RSA host key, which OpenSSH refuses by default.
    private var sshOptions: [String] {
        var args = [
            "-o", "HostKeyAlgorithms=+ssh-rsa",
            "-o", "PubkeyAcceptedAlgorithms=+ssh-rsa",
            "-o", "StrictHostKeyChecking=accept-new",
            // Quoted: ssh splits this option on whitespace, and an unquoted
            // "Application Support" made it write to ~/Library/Application.
            "-o", "UserKnownHostsFile=\"\(Self.knownHostsPath)\"",
            "-o", "ConnectTimeout=8",
            "-o", "BatchMode=yes",
        ]
        if let identityFile {
            args += ["-i", identityFile, "-o", "IdentitiesOnly=yes"]
        }
        return args
    }

    private static var knownHostsPath: String {
        let dir = URL.applicationSupportDirectory
            .appendingPathComponent("RmMirror", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("known_hosts").path
    }

    private func sshProcess(_ remoteCommand: String, options: [String] = []) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = sshOptions + options + ["root@\(Self.host)", remoteCommand]
        return process
    }

    /// Runs one command on the tablet and waits for it to finish, feeding it a
    /// file if there is one to feed.
    @discardableResult
    private func run(
        _ remoteCommand: String, input: URL? = nil, retrying: Bool = false
    ) throws -> String {
        // ConnectTimeout only covers connecting. With the cable pulled any
        // later, ssh would sit there until TCP gave up, minutes from now.
        let process = sshProcess(
            remoteCommand, options: ["-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2"])

        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        // The file itself rather than a pipe we fill: if ssh dies halfway, as
        // it does when the cable comes out, writing to that pipe raises SIGPIPE
        // and takes the whole app down.
        process.standardInput = try input.map(FileHandle.init(forReadingFrom:)) ?? .nullDevice

        try process.run()

        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let message = String(decoding: stderr, as: UTF8.self)
            // A tablet OS update regenerates the dropbear host keys. The only
            // way to reach 10.11.99.1 is the USB cable, so forget the old key
            // and trust the new one, as accept-new would have on first contact.
            if !retrying, message.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
                try? FileManager.default.removeItem(atPath: Self.knownHostsPath)
                return try run(remoteCommand, input: input, retrying: true)
            }
            if message.contains("Permission denied") || message.contains("publickey") {
                throw ConnectionError.authenticationFailed
            }
            throw ConnectionError.sshFailed(status: process.terminationStatus, output: message)
        }
        return String(decoding: stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Uploads the agent if the tablet doesn't already have this exact build,
    /// then starts it. Returns a handle whose lifetime bounds the agent's.
    func startAgent(maxFPS: Double) throws -> AgentProcess {
        guard let url = Bundle.module.url(forResource: "rm-agent", withExtension: nil),
            let binary = try? Data(contentsOf: url)
        else {
            throw ConnectionError.agentResourceMissing
        }

        // While we are there, clear out any agent left over from a previous run,
        // and give it a moment to let go of the port.
        let remoteDigest = try run(
            """
            md5sum \(Self.remotePath) 2>/dev/null | cut -d' ' -f1
            kill $(pidof rm-agent) 2>/dev/null && sleep 1
            true
            """)
        let localDigest = Insecure.MD5.hash(data: binary)
            .map { String(format: "%02x", $0) }.joined()

        if remoteDigest != localDigest {
            // Write to a temporary name and move into place: overwriting a
            // running binary fails with ETXTBSY.
            try run(
                """
                cat > \(Self.remotePath).new \
                && chmod +x \(Self.remotePath).new \
                && mv \(Self.remotePath).new \(Self.remotePath)
                """,
                input: url)
        }

        let process = sshProcess(
            "exec \(Self.remotePath) -listen \(Self.host):\(Self.port) "
                + "-maxfps \(String(format: "%.1f", maxFPS)) -clientwait 30s")

        let inPipe = Pipe()
        let logPipe = Pipe()
        process.standardInput = inPipe
        // Both streams go to the same pipe, and it must actually be drained:
        // the agent logs periodically, and an unread pipe fills its 64 KB
        // buffer and then blocks the agent mid-write.
        process.standardOutput = logPipe
        process.standardError = logPipe

        logPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { logLine("agent", text) }
        }

        try process.run()

        return AgentProcess(process: process, stdin: inPipe, log: logPipe)
    }

    /// Whether the tablet's USB network interface exists on this machine at
    /// all — that is, whether the cable is in.
    ///
    /// This is the difference between "no reMarkable is connected" and "one is
    /// connected but not answering yet", and the two deserve different things
    /// on screen. It reads the interface list, so it is instant and cannot
    /// block the way a connection attempt can.
    static func hasUSBLink() -> Bool {
        // The tablet hands out addresses on its own /24; either end being
        // present means the link is up.
        let prefix = host.split(separator: ".").prefix(3).joined(separator: ".") + "."

        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return false }
        defer { freeifaddrs(head) }

        for interface in sequence(first: head, next: { $0.pointee.ifa_next }) {
            guard let addr = interface.pointee.ifa_addr,
                addr.pointee.sa_family == UInt8(AF_INET),
                interface.pointee.ifa_flags & UInt32(IFF_UP) != 0
            else { continue }

            var storage = sockaddr_in()
            memcpy(&storage, addr, MemoryLayout<sockaddr_in>.size)
            if String(cString: inet_ntoa(storage.sin_addr)).hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    /// Cheap check for whether the tablet is plugged in and its USB network is up.
    ///
    /// Deliberately a non-blocking connect polled with a deadline. A plain
    /// blocking connect cannot be bounded here: macOS ignores `SO_SNDTIMEO`
    /// for connect, so a cable that is in but not yet answering — precisely
    /// what you get for a second or two after replugging — stalls for the
    /// kernel's full 75-second TCP timeout, freezing the whole retry loop.
    static func isDeviceReachable(timeout: TimeInterval = 0.7) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(22).bigEndian
        address.sin_addr.s_addr = inet_addr(host)

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else { return false }

        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        // Anything else — no route, refused — is an immediate no.
        guard errno == EINPROGRESS else { return false }

        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, Int32(timeout * 1000)) == 1 else { return false }

        // Writable only means the attempt finished; SO_ERROR says how.
        var socketError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
            return false
        }
        return socketError == 0
    }
}
