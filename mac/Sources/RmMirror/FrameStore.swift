import CoreGraphics
import Foundation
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
/// drains them on the next draw. The lock is held while a frame is decoded and
/// while its tiles are uploaded, so neither ever sees half of the other's work.
final class FrameStore {
    private let lock = NSLock()
    private var pending: [DirtyRect] = []

    private var decoder: FrameDecoder?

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

    /// Returns whether the frame changed anything, so the caller can tell a real
    /// one from the tablet's empty keep-alive.
    func apply(body: Data, compressed: Bool, rawLength: Int) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let decoder else { return false }
        let rects = try decoder.decode(body: body, compressed: compressed, rawLength: rawLength)
        pending.append(contentsOf: rects)
        return !rects.isEmpty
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
