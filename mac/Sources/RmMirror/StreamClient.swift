import CoreGraphics
import Foundation
import Network
import QuartzCore

/// Where the pen is, in framebuffer pixels, while it is near enough the glass
/// for the digitizer to see it.
struct PenPointer: Equatable {
    var x: Int
    var y: Int
    /// On the glass rather than hovering above it.
    var touching: Bool
}

/// Shared frame state between the network thread and the renderer.
///
/// The decoder writes pixels and accumulates dirty rectangles; the renderer
/// drains them on the next draw. The lock is held only for the drain, never
/// across decoding or GPU work.
final class FrameStore {
    private let lock = NSLock()
    private var pending: [DirtyRect] = []

    private(set) var decoder: FrameDecoder?

    /// Kept under a lock of its own: the frame lock is held across a whole
    /// decode, and the pointer should not have to queue behind one.
    private let penLock = NSLock()
    private var penPointer: PenPointer?

    /// Where the pen has been lately, oldest first, for playing strokes back.
    private var penTrail: [PenSample] = []
    /// Enough for the slowest capture rate, where ink is ten seconds old when
    /// it gets here.
    private static let trailSeconds = 25.0

    /// nil while the pen is out of range.
    var pen: PenPointer? {
        get {
            penLock.lock()
            defer { penLock.unlock() }
            return penPointer
        }
        set {
            // Timed here, on arrival, rather than when the renderer gets round
            // to it: playback is only as even as these times are.
            let now = CACurrentMediaTime()
            penLock.lock()
            defer { penLock.unlock() }
            let last = newValue ?? penPointer
            penPointer = newValue
            guard let last else { return }
            penTrail.append(
                PenSample(
                    time: now, x: Float(last.x), y: Float(last.y),
                    inRange: newValue != nil, touching: newValue?.touching ?? false))
            // Cleared out in batches, as it costs a shuffle of the whole array.
            if penTrail.count > 3000 {
                penTrail.removeAll { $0.time < now - Self.trailSeconds }
            }
        }
    }

    /// The pen's reports since a moment, and the one before, which is where it
    /// was at that moment.
    func trail(since time: Double) -> [PenSample] {
        penLock.lock()
        defer { penLock.unlock() }
        guard let first = penTrail.lastIndex(where: { $0.time <= time }) else { return penTrail }
        return Array(penTrail[first...])
    }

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
        pen = nil
    }

    /// Returns how many rectangles the frame carried, so the caller can tell a
    /// real frame from the tablet's empty keep-alive.
    @discardableResult
    func apply(body: Data, compressed: Bool, rawLength: Int) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let decoder else { return 0 }
        let rects = try decoder.decode(body: body, compressed: compressed, rawLength: rawLength)
        pending.append(contentsOf: rects)
        return rects.count
    }

    /// A still of the screen as it stands, at the tablet's full resolution, or
    /// nil before the first frame has arrived.
    ///
    /// Taken under the same lock as decoding, so it can never catch a frame
    /// half-written.
    func snapshot() -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let decoder else { return nil }
        return Screenshot.image(
            fromBGRA: decoder.pixels, bytesPerRow: decoder.bytesPerRow,
            width: decoder.info.width, height: decoder.info.height)
    }

    /// Hands the renderer everything that changed since the last call, which
    /// may be nothing.
    func drain(_ body: (FrameDecoder, [DirtyRect]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard let decoder else { return }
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
    var onOrientation: (@Sendable (UInt8) -> Void)?
    var onFrame: (@Sendable () -> Void)?
    var onPen: (@Sendable () -> Void)?
    var onStats: (@Sendable (StreamStats) -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    private var buffer = Data()
    private var info: StreamInfo?

    private var frameCount = 0
    private var byteCount = 0
    private var windowStart = Date()
    private var isReady = false

    /// Read from the main actor by the session's watchdog, written on `queue`,
    /// hence the lock.
    private let activityLock = NSLock()
    private var lastMessage = Date()

    /// How long the tablet has been silent. The agent heartbeats every two
    /// seconds, so anything much larger than that means trouble.
    var secondsSinceLastMessage: TimeInterval {
        activityLock.lock()
        defer { activityLock.unlock() }
        return Date().timeIntervalSince(lastMessage)
    }

    private func noteActivity() {
        activityLock.lock()
        defer { activityLock.unlock() }
        lastMessage = Date()
    }

    /// Frame header flag bits, matching the agent's.
    private static let flagLZ4: UInt8 = 1 << 0
    private static let flagOrientation: UInt8 = 1 << 1
    private static let flagPen: UInt8 = 1 << 2

    /// NWConnection retries a refused endpoint indefinitely, sitting in
    /// `.waiting` without ever reporting an error. If the agent died before it
    /// bound the port, that left the window on "Connecting to stream…" forever,
    /// so give becoming ready a deadline of its own.
    private static let readyTimeout: TimeInterval = 10

    init(store: FrameStore) {
        self.store = store
    }

    enum StreamError: LocalizedError {
        case badHeader
        case disconnected
        case timedOut

        var errorDescription: String? {
            switch self {
            case .badHeader: return "The tablet sent an unrecognized stream header."
            case .disconnected: return "The connection to the reMarkable closed."
            case .timedOut: return "The reMarkable did not accept the video connection."
            }
        }
    }

    func connect() {
        noteActivity()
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
                self.isReady = true
                self.noteActivity()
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

        // The handler above and this block both run on `queue`, so reading
        // `isReady` here needs no further synchronisation.
        queue.asyncAfter(deadline: .now() + Self.readyTimeout) { [weak self] in
            guard let self, !self.isReady, self.connection === connection else { return }
            self.onError?(StreamError.timedOut)
        }
    }

    /// Tells the tablet whether anyone is actually looking. When the mirror
    /// window is hidden the agent stops capturing entirely, which takes the
    /// tablet from idling to doing nothing at all.
    func setWatching(_ watching: Bool) {
        guard let connection else { return }
        // Resuming restarts the heartbeat from now, so the stall watchdog must
        // not count the paused stretch against the tablet.
        if watching { noteActivity() }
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
        isReady = false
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
                self.noteActivity()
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

            // Not a frame: the tablet telling us it rotated. It rides the same
            // header so it stays in order with the pixels around it.
            if (flags & Self.flagOrientation) != 0 {
                if let code = body.first { onOrientation?(code) }
                continue
            }

            // Nor is this: where the pen is hovering. State byte, then x and y
            // as u16 — state 0 means it has left the digitizer's range.
            if (flags & Self.flagPen) != 0 {
                let bytes = [UInt8](body)
                guard bytes.count >= 5 else { continue }
                store.pen =
                    bytes[0] == 0
                    ? nil
                    : PenPointer(
                        x: Int(UInt16(bytes[1]) | UInt16(bytes[2]) << 8),
                        y: Int(UInt16(bytes[3]) | UInt16(bytes[4]) << 8),
                        touching: bytes[0] == 2)
                onPen?()
                continue
            }

            let rects: Int
            do {
                rects = try store.apply(
                    body: body, compressed: (flags & Self.flagLZ4) != 0, rawLength: rawLength)
            } catch {
                onError?(error)
                return
            }

            // An empty frame is the tablet's keep-alive, not a picture. It has
            // already counted as activity above, which is its whole purpose;
            // beyond that it must not drive a redraw or inflate the frame rate
            // the toolbar reports — at a slow capture rate the keep-alives far
            // outnumber the frames.
            guard rects > 0 else { continue }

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
