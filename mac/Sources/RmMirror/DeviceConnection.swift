import CryptoKit
import Foundation
import Network

/// The way to the tablet.
enum Link: Equatable, Sendable {
    case usb
    /// The tablet's address on the network both ends are on.
    case wifi(String)

    var host: String {
        switch self {
        case .usb: return DeviceConnection.usbHost
        case .wifi(let address): return address
        }
    }

    var isWiFi: Bool { self != .usb }
}

/// Deploys and launches the capture agent on the tablet over SSH.
///
/// On USB, SSH is used only for control, and the pixels come back over a plain
/// TCP socket: nobody else is on that cable, so encrypting them would be work
/// for nothing. Wi-Fi has other people on it, so there they come through a
/// tunnel in the ssh connection that launched the agent. That costs the tablet
/// about 0.1 s of CPU per megabyte, which is 1 ms for a typical piece of
/// handwriting against the 61 ms it took to look at the screen.
///
/// Nothing is installed: the agent is written to /tmp, which is a tmpfs, so it
/// vanishes when the tablet reboots.
///
/// Immutable after construction, so it is safe to use from the background task
/// that performs the (blocking) SSH work.
final class DeviceConnection: @unchecked Sendable {
    static let usbHost = "10.11.99.1"
    static let port: UInt16 = 9876
    static let remotePath = "/tmp/rm-agent"

    enum ConnectionError: LocalizedError {
        case agentResourceMissing
        case sshFailed(status: Int32, output: String)
        case authenticationFailed
        case identityNotRecognized
        case agentDidNotStart(String)
        case tabletNotOnWiFi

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
            case .identityNotRecognized:
                return """
                    The tablet at this address isn't the one you paired, or its \
                    software was updated since. Connect it with the USB cable once.
                    """
            case .agentDidNotStart(let log):
                return "The capture agent did not start. \(log)"
            case .tabletNotOnWiFi:
                return "The tablet isn't on Wi-Fi. Connect it in its settings, then try again."
            }
        }
    }

    /// A running agent. Killing this tears the agent down on the tablet.
    ///
    /// Created on a background task and then handed to the main actor.
    /// Foundation's Process and Pipe are safe for the small set of operations
    /// used here, and `terminate()` guards on `isRunning`.
    final class AgentProcess: @unchecked Sendable {
        /// Where to dial for the pixels.
        let endpoint: NWEndpoint
        private let process: Process
        /// Held open deliberately: the agent watches stdin and exits when this
        /// pipe closes, so the tablet is never left with a stray process.
        private let stdin: Pipe
        private let log: Pipe

        init(endpoint: NWEndpoint, process: Process, stdin: Pipe, log: Pipe) {
            self.endpoint = endpoint
            self.process = process
            self.stdin = stdin
            self.log = log
        }

        func terminate() {
            log.fileHandleForReading.readabilityHandler = nil
            // ssh leaves its end of the tunnel behind.
            if case .unix(let path) = endpoint { unlink(path) }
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
    private func sshOptions(for link: Link) -> [String] {
        var args = [
            "-o", "HostKeyAlgorithms=+ssh-rsa",
            "-o", "PubkeyAcceptedAlgorithms=+ssh-rsa",
            // Quoted: ssh splits this option on whitespace, and an unquoted
            // "Application Support" made it write to ~/Library/Application.
            "-o", "UserKnownHostsFile=\"\(Self.knownHostsPath)\"",
            "-o", "ConnectTimeout=8",
            "-o", "BatchMode=yes",
        ]
        switch link {
        case .usb:
            args += ["-o", "StrictHostKeyChecking=accept-new"]
        case .wifi:
            // The cable can only lead to the tablet, so whatever key it showed
            // there is its own. An address on a network could be anybody's:
            // hold it to that same key, and never learn a new one here.
            args += [
                "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
                "-o", "HostKeyAlias=\(Self.usbHost)",
            ]
        }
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

    private func sshProcess(
        _ remoteCommand: String, over link: Link, options: [String] = []
    ) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = sshOptions(for: link) + options
            + ["root@\(link.host)", remoteCommand]
        return process
    }

    /// ConnectTimeout only covers connecting. With the cable pulled any later,
    /// ssh would sit there until TCP gave up, minutes from now.
    private static let noticeLostLink = [
        "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
    ]

    /// Runs one command on the tablet and waits for it to finish, feeding it a
    /// file if there is one to feed.
    @discardableResult
    private func run(
        _ remoteCommand: String, over link: Link, input: URL? = nil, retrying: Bool = false
    ) throws -> String {
        let process = sshProcess(remoteCommand, over: link, options: Self.noticeLostLink)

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
            if link.isWiFi, message.contains("Host key verification failed") {
                throw ConnectionError.identityNotRecognized
            }
            // A tablet OS update regenerates the dropbear host keys. The only
            // way to reach 10.11.99.1 is the USB cable, so forget the old key
            // and trust the new one, as accept-new would have on first contact.
            if !retrying, message.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
                try? FileManager.default.removeItem(atPath: Self.knownHostsPath)
                return try run(remoteCommand, over: link, input: input, retrying: true)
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
    func startAgent(over link: Link, maxFPS: Double) throws -> AgentProcess {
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
            """, over: link)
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
                """, over: link, input: url)
        }

        let endpoint: NWEndpoint
        let listenHost: String
        var agentOptions = "-maxfps \(String(format: "%.1f", maxFPS)) -clientwait 30s"
        var sshExtras: [String] = []
        switch link {
        case .usb:
            listenHost = Self.usbHost
            endpoint = .hostPort(host: .init(listenHost), port: .init(rawValue: Self.port)!)
        case .wifi:
            // Loopback on the tablet, so nothing on the network can reach it,
            // and a socket file at this end, so no other user of this Mac can.
            listenHost = "127.0.0.1"
            let path = NSTemporaryDirectory() + "rm-mirror.sock"
            endpoint = .unix(path: path)
            // Two or three of our answers missed. See StreamClient.answersHeartbeats.
            agentOptions += " -clientsilence 15s"
            sshExtras = [
                "-L", "\(path):\(listenHost):\(Self.port)",
                "-o", "ExitOnForwardFailure=yes", "-o", "StreamLocalBindUnlink=yes",
            ] + Self.noticeLostLink
        }
        let process = sshProcess(
            "exec \(Self.remotePath) -listen \(listenHost):\(Self.port) \(agentOptions)",
            over: link, options: sshExtras)

        let inPipe = Pipe()
        let logPipe = Pipe()
        process.standardInput = inPipe
        // Both streams go to the same pipe, and it must actually be drained:
        // the agent logs periodically, and an unread pipe fills its 64 KB
        // buffer and then blocks the agent mid-write.
        process.standardOutput = logPipe
        process.standardError = logPipe

        let startup = AgentStartup()
        logPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                startup.ended()
                return
            }
            let text = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                logLine("agent", text)
                startup.logged(text)
            }
        }

        try process.run()

        let agent = AgentProcess(
            endpoint: endpoint, process: process, stdin: inPipe, log: logPipe)
        // Dialling too early is worse than slow over a tunnel: ssh accepts the
        // connection at once, finds nobody behind it, and hangs up.
        guard startup.waitUntilListening(timeout: 10) else {
            agent.terminate()
            throw ConnectionError.agentDidNotStart(startup.lastWords)
        }
        return agent
    }

    /// Follows the agent's log until it says that it is listening.
    ///
    /// Unchecked because the lock covers everything that changes.
    private final class AgentStartup: @unchecked Sendable {
        private let lock = NSLock()
        private let settled = DispatchSemaphore(value: 0)
        private var isListening = false
        private var log = ""

        func logged(_ text: String) {
            lock.withLock {
                guard !isListening else { return }
                log += text + "\n"
                guard log.contains("listening on") else { return }
                isListening = true
                settled.signal()
            }
        }

        func ended() { settled.signal() }

        func waitUntilListening(timeout: TimeInterval) -> Bool {
            _ = settled.wait(timeout: .now() + timeout)
            return lock.withLock { isListening }
        }

        var lastWords: String {
            lock.withLock { log.split(separator: "\n").last.map(String.init) ?? "" }
        }
    }

    // MARK: - Wi-Fi

    /// Whether the tablet accepts ssh over Wi-Fi, and its address there.
    /// Asked over the cable, which is what makes the answer trustworthy.
    func wifiStatus() throws -> (acceptsSSH: Bool, address: String?) {
        // Firmware before 3.20 has no such switch, and always accepts.
        let lines = try run(
            """
            if command -v rm-ssh-over-wlan >/dev/null; then
                systemctl is-active --quiet dropbear-wlan.socket && echo on || echo off
            else
                echo on
            fi
            ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1
            """, over: .usb
        ).split(separator: "\n").map(String.init)
        return (lines.first == "on", lines.dropFirst().first)
    }

    /// The tablet's own switch, kept in its home partition: it survives reboots
    /// and updates, so unlike everything else here it has to be asked for.
    func setSSHOverWiFi(_ on: Bool) throws {
        try run("rm-ssh-over-wlan \(on ? "on" : "off")", over: .usb)
    }

    /// Looks for the tablet on the network, returning its address if it is
    /// awake and answering. Blocks, for several seconds if it is not.
    ///
    /// By name first: the tablet answers for itself over mDNS, so that follows
    /// it to another address or another network. The last address that worked is
    /// for networks that drop multicast.
    static func findOnWiFi(lastAddress: String?) -> String? {
        var candidates = addresses(of: "remarkable.local")
        if let lastAddress, !candidates.contains(lastAddress) { candidates.append(lastAddress) }
        // The name stays cached for two minutes, so just after unplugging it
        // can still stand for the cable.
        return candidates.first { $0 != usbHost && isReachable($0, timeout: 2) }
    }

    private static func addresses(of name: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &head) == 0, let head else { return [] }
        defer { freeaddrinfo(head) }

        return sequence(first: head, next: { $0.pointee.ai_next }).compactMap { entry in
            guard let address = entry.pointee.ai_addr else { return nil }
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                String(cString: inet_ntoa($0.pointee.sin_addr))
            }
        }
    }

    // MARK: - Reachability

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
        let prefix = usbHost.split(separator: ".").prefix(3).joined(separator: ".") + "."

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

    /// Cheap check for whether the tablet answers at an address.
    ///
    /// Deliberately a non-blocking connect polled with a deadline. A plain
    /// blocking connect cannot be bounded here: macOS ignores `SO_SNDTIMEO`
    /// for connect, so a cable that is in but not yet answering — precisely
    /// what you get for a second or two after replugging — stalls for the
    /// kernel's full 75-second TCP timeout, freezing the whole retry loop.
    static func isReachable(_ host: String, timeout: TimeInterval = 0.7) -> Bool {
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
