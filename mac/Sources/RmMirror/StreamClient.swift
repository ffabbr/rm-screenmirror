import Foundation
import Network

/// Shared frame state between the network thread and the renderer.
///
/// The decoder writes pixels and accumulates dirty rectangles; the renderer
/// drains them on the next draw. The lock is held only for the drain, never
/// across decoding or GPU work.
final class FrameStore {
    private let lock = NSLock()
    private var pending: [DirtyRect] = []

    private(set) var decoder: FrameDecoder?

    var info: StreamInfo? { decoder?.info }

    func begin(info: StreamInfo) {
        lock.lock()
        defer { lock.unlock() }
        decoder = FrameDecoder(info: info)
        pending.removeAll()
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        decoder = nil
        pending.removeAll()
    }

    func apply(body: Data, compressed: Bool, rawLength: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let decoder else { return }
        let rects = try decoder.decode(body: body, compressed: compressed, rawLength: rawLength)
        pending.append(contentsOf: rects)
    }

    /// Hands the renderer everything that changed since the last call.
    func drain(_ body: (FrameDecoder, [DirtyRect]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard let decoder, !pending.isEmpty else { return }
        body(decoder, pending)
        pending.removeAll(keepingCapacity: true)
    }
}

/// Live statistics, for the window's status readout.
struct StreamStats {
    var fps: Double = 0
    var kilobytesPerSecond: Double = 0
}

/// Reads the tile stream from the tablet and feeds it into a FrameStore.
///
/// All mutable state is confined to the serial `queue` that NWConnection
/// delivers its callbacks on; the callbacks below hop to the main actor.
final class StreamClient: @unchecked Sendable {
    private let store: FrameStore
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "rm.stream")

    var onReady: (@Sendable (StreamInfo) -> Void)?
    var onFrame: (@Sendable () -> Void)?
    var onStats: (@Sendable (StreamStats) -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    private var buffer = Data()
    private var info: StreamInfo?

    private var frameCount = 0
    private var byteCount = 0
    private var windowStart = Date()

    init(store: FrameStore) {
        self.store = store
    }

    enum StreamError: LocalizedError {
        case badHeader
        case disconnected

        var errorDescription: String? {
            switch self {
            case .badHeader: return "The tablet sent an unrecognized stream header."
            case .disconnected: return "The connection to the reMarkable closed."
            }
        }
    }

    func connect() {
        let endpoint = NWEndpoint.hostPort(
            host: .init(DeviceConnection.host),
            port: .init(rawValue: DeviceConnection.port)!)

        let options = NWProtocolTCP.Options()
        // Latency matters much more than packet efficiency on a USB link.
        options.noDelay = true
        let connection = NWConnection(to: endpoint, using: .init(tls: nil, tcp: options))
        self.connection = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receive()
            case .failed(let error):
                self.onError?(error)
            case .cancelled:
                break
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Tells the tablet whether anyone is actually looking. When the mirror
    /// window is hidden the agent stops capturing entirely, which takes the
    /// tablet from idling to doing nothing at all.
    func setWatching(_ watching: Bool) {
        guard let connection else { return }
        connection.send(
            content: Data([watching ? 0x01 : 0x00]), completion: .contentProcessed { _ in })
    }

    /// Changes how often the tablet captures, without restarting the agent —
    /// so dragging the settings slider stays smooth.
    func setCaptureRate(fps: Double) {
        guard let connection else { return }
        let milliseconds = UInt32((1000 / max(fps, 0.01)).rounded())
        var message = Data([0x02])
        withUnsafeBytes(of: milliseconds.littleEndian) { message.append(contentsOf: $0) }
        connection.send(content: message, completion: .contentProcessed { _ in })
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        info = nil
        store.reset()
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let error {
                self.onError?(error)
                return
            }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.byteCount += data.count
                self.consume()
            }
            if isComplete {
                self.onError?(StreamError.disconnected)
                return
            }
            self.receive()
        }
    }

    /// Pulls whole messages out of the byte stream, leaving any partial tail
    /// for the next receive.
    private func consume() {
        while true {
            if info == nil {
                guard buffer.count >= StreamInfo.headerLength else { return }
                guard let parsed = StreamInfo(header: Data(buffer.prefix(StreamInfo.headerLength)))
                else {
                    onError?(StreamError.badHeader)
                    return
                }
                buffer.removeFirst(StreamInfo.headerLength)
                info = parsed
                store.begin(info: parsed)
                onReady?(parsed)
                continue
            }

            // Frame header: flags u8, compressed length u32, raw length u32.
            guard buffer.count >= 9 else { return }
            // Index off startIndex, not 0: a Data slice keeps the base index of
            // the buffer it came from, so absolute offsets are wrong here.
            let base = buffer.startIndex
            let header = [UInt8](buffer[base..<(base + 9)])
            let flags = header[0]
            let compressedLength = Int(
                UInt32(header[1]) | UInt32(header[2]) << 8 | UInt32(header[3]) << 16
                    | UInt32(header[4]) << 24)
            let rawLength = Int(
                UInt32(header[5]) | UInt32(header[6]) << 8 | UInt32(header[7]) << 16
                    | UInt32(header[8]) << 24)

            guard buffer.count >= 9 + compressedLength else { return }
            let body = Data(buffer[(base + 9)..<(base + 9 + compressedLength)])
            buffer.removeFirst(9 + compressedLength)

            do {
                try store.apply(
                    body: body, compressed: (flags & 1) != 0, rawLength: rawLength)
            } catch {
                onError?(error)
                return
            }

            frameCount += 1
            onFrame?()
            reportStats()
        }
    }

    private func reportStats() {
        let elapsed = Date().timeIntervalSince(windowStart)
        guard elapsed >= 1 else { return }
        onStats?(
            StreamStats(
                fps: Double(frameCount) / elapsed,
                kilobytesPerSecond: Double(byteCount) / elapsed / 1024))
        frameCount = 0
        byteCount = 0
        windowStart = Date()
    }
}
