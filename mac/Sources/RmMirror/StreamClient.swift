import Foundation
import Network

/// Reads the tile stream from the tablet and feeds it into a FrameStore.
///
/// All mutable state is confined to the serial `queue` that NWConnection
/// delivers its callbacks on, except for `lastMessage`, which has a lock. The
/// `on…` callbacks are set before `connect()` and called on that queue.
final class StreamClient: @unchecked Sendable {
    private let store: FrameStore
    private let connection: NWConnection
    /// Whether to tell the agent now and then that we are still here. Through a
    /// tunnel it has no other way to find out that we are not.
    ///
    /// Said in reply to its heartbeats rather than on a timer of our own: a
    /// hidden app's timers are at the mercy of App Nap, and a hidden mirror is
    /// exactly when nothing else is being said.
    private let answersHeartbeats: Bool
    private var lastAnswer = Date.distantPast
    private let queue = DispatchQueue(label: "rm.stream")

    var onReady: (@Sendable () -> Void)?
    var onOrientation: (@Sendable (UInt8) -> Void)?
    /// Something to redraw: new pixels, or the pen has moved.
    var onChange: (@Sendable () -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    /// Received but not yet a whole message.
    private var buffer = Data()
    private var hasHeader = false
    private var isReady = false
    /// Set on the way out, whether we hung up or the stream failed. Nothing is
    /// reported and nothing is stored after that.
    private var isClosed = false

    /// Read from the main actor by the session's watchdog, written on `queue`,
    /// hence the lock.
    private let activityLock = NSLock()
    private var lastMessage = Date()

    /// How long the tablet has been silent. The agent heartbeats every two
    /// seconds, so anything much larger than that means trouble.
    var secondsSinceLastMessage: TimeInterval {
        activityLock.withLock { Date().timeIntervalSince(lastMessage) }
    }

    private func noteActivity() {
        activityLock.withLock { lastMessage = Date() }
    }

    /// Every message opens with flags u8, body length u32 and decompressed
    /// length u32. The flag bits match the agent's `protocol.go`.
    private static let messageHeaderLength = 9
    private static let flagLZ4: UInt8 = 1 << 0
    private static let flagOrientation: UInt8 = 1 << 1
    private static let flagPen: UInt8 = 1 << 2

    /// NWConnection retries a refused endpoint indefinitely, sitting in
    /// `.waiting` without ever reporting an error. If the agent died before it
    /// bound the port, that left the window on "Connecting to stream…" forever,
    /// so give becoming ready a deadline of its own.
    private static let readyTimeout: TimeInterval = 10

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

    init(store: FrameStore, endpoint: NWEndpoint, answersHeartbeats: Bool) {
        self.store = store
        self.answersHeartbeats = answersHeartbeats
        let options = NWProtocolTCP.Options()
        // Latency matters much more than packet efficiency here.
        options.noDelay = true
        connection = NWConnection(to: endpoint, using: .init(tls: nil, tcp: options))
    }

    func connect() {
        noteActivity()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.isReady = true
                self.noteActivity()
                self.receive()
            case .failed(let error):
                self.fail(error)
            default:
                break
            }
        }
        connection.start(queue: queue)

        queue.asyncAfter(deadline: .now() + Self.readyTimeout) { [weak self] in
            guard let self, !self.isReady else { return }
            self.fail(StreamError.timedOut)
        }
    }

    /// Hangs up and empties the store. Waits for a message that is being
    /// decoded right now, so that nothing lands in the store afterwards.
    func disconnect() {
        connection.cancel()
        queue.sync {
            isClosed = true
            store.reset()
        }
    }

    private func fail(_ error: Error) {
        guard !isClosed else { return }
        isClosed = true
        onError?(error)
    }

    /// Tells the tablet whether anyone is actually looking. When the mirror
    /// window is hidden the agent stops capturing entirely, which takes the
    /// tablet from idling to doing nothing at all.
    func setWatching(_ watching: Bool) {
        // The stall watchdog does not run while the window is hidden, so give
        // the link a fresh start rather than judging it by what it missed.
        if watching { noteActivity() }
        send(Data([watching ? 0x01 : 0x00]))
    }

    /// Changes how often the tablet captures, without restarting the agent —
    /// so dragging the settings slider stays smooth.
    func setCaptureRate(fps: Double) {
        let milliseconds = UInt32((1000 / max(fps, 0.01)).rounded())
        send(Data([0x02]) + withUnsafeBytes(of: milliseconds.littleEndian) { Data($0) })
    }

    private func answer() {
        guard answersHeartbeats, Date().timeIntervalSince(lastAnswer) > 4 else { return }
        lastAnswer = Date()
        send(Data([0x03]))
    }

    private func send(_ message: Data) {
        connection.send(content: message, completion: .contentProcessed { _ in })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }

            if let error { return self.fail(error) }
            if let data, !data.isEmpty {
                self.noteActivity()
                self.answer()
                self.buffer.append(data)
                do {
                    try self.consume()
                } catch {
                    return self.fail(error)
                }
            }
            if isComplete { return self.fail(StreamError.disconnected) }
            self.receive()
        }
    }

    /// Handles every whole message in the buffer, leaving any partial tail for
    /// the next receive.
    private func consume() throws {
        var unread = buffer[...]
        // Not `removeFirst` on the buffer itself: that only moves its start
        // index, and Data then keeps every byte the tablet has ever sent.
        defer {
            if unread.count < buffer.count { buffer = Data(unread) }
        }

        if !hasHeader {
            guard unread.count >= StreamInfo.headerLength else { return }
            guard let info = StreamInfo(header: unread) else { throw StreamError.badHeader }
            unread = unread.dropFirst(StreamInfo.headerLength)
            hasHeader = true
            store.begin(info: info)
            onReady?()
        }

        while unread.count >= Self.messageHeaderLength {
            let flags = unread.littleEndian(at: 0, as: UInt8.self)
            let length = Int(unread.littleEndian(at: 1, as: UInt32.self))
            let rawLength = Int(unread.littleEndian(at: 5, as: UInt32.self))
            guard unread.count >= Self.messageHeaderLength + length else { return }

            let body = unread.dropFirst(Self.messageHeaderLength).prefix(length)
            unread = unread.dropFirst(Self.messageHeaderLength + length)
            try handle(body, flags: flags, rawLength: rawLength)
        }
    }

    private func handle(_ body: Data, flags: UInt8, rawLength: Int) throws {
        // Not a frame: the tablet telling us it rotated. It rides the same
        // header so it stays in order with the pixels around it.
        if flags & Self.flagOrientation != 0 {
            if let code = body.first { onOrientation?(code) }
            return
        }

        // Nor is this: where the pen is hovering. State byte, then x and y
        // as u16 — state 0 means it has left the digitizer's range.
        if flags & Self.flagPen != 0 {
            guard body.count >= 5 else { return }
            let state = body.littleEndian(at: 0, as: UInt8.self)
            store.pen = state == 0
                ? nil
                : PenPointer(
                    x: Int(body.littleEndian(at: 1, as: UInt16.self)),
                    y: Int(body.littleEndian(at: 3, as: UInt16.self)),
                    touching: state == 2)
            onChange?()
            return
        }

        let changed = try store.apply(
            body: body, compressed: flags & Self.flagLZ4 != 0, rawLength: rawLength)
        // An empty frame is the tablet's keep-alive, not a picture. It has
        // already counted as activity, which is its whole purpose; beyond that
        // it must not drive a redraw.
        if changed { onChange?() }
    }
}
