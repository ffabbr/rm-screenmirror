import Foundation

/// One report of where the pen was, and when it reached us.
struct PenSample {
    var time: Double
    var x: Float
    var y: Float
    var inRange: Bool
    var touching: Bool
}

/// Plays strokes back as they were written instead of a frame at a time.
///
/// The tablet can look at its screen fifteen times a second at best, so ink
/// arrives in lumps: a whole piece of a stroke at once, then nothing. The pen's
/// position arrives four times as often, though, and is enough to tell when
/// each pixel of that lump was drawn. So new ink is held back, and let out in
/// the order and at the speed the pen laid it down, a fixed delay behind.
///
/// The delay is what buys the smoothness. It has to outlast the longest that
/// ink can take to get here, or the playback catches up with the stream and has
/// to wait for it, which is the stutter all over again.
///
/// It all happens here: the tablet neither knows nor works any harder.
final class StrokeSmoother {
    let decoder: FrameDecoder

    /// What to show, in the decoder's layout: its pixels, less whatever is
    /// being held back.
    let pixels: UnsafeMutablePointer<UInt8>

    private let width: Int
    private let height: Int
    private let shown: UnsafeMutablePointer<UInt32>
    private let held: UnsafeMutablePointer<Bool>
    private var waiting: [(time: Double, index: Int)] = []

    /// How far behind the pen playback runs.
    private(set) var delay = 0.2
    /// The moment being played back, on the same clock as the pen samples.
    private(set) var playhead = -Double.infinity

    /// Ink further than this from the pen's path is not the pen's. Wide enough
    /// for the highlighter, and for the digitizer being a little off.
    private static let reach: Float = 40
    /// More than this is a new page, and not worth looking at pixel by pixel.
    private static let mostInk = 200_000
    /// How long ink takes to turn up even when the tablet looks immediately:
    /// its own drawing, about 60 ms to capture, and some slack.
    private static let latency = 0.13
    /// How much further behind than expected playback may be pushed.
    private static let patience = 0.3
    /// Ink any younger than this cannot have got here yet.
    private static let soonest = 0.05

    /// How recent the ink in the last frame was. Frames arrive in order, so
    /// the next one's ink is newer, which settles most of the cases where the
    /// pen has crossed its own path.
    private var newestInk = -Double.infinity

    /// The delay to expect at a capture rate, before seeing any ink.
    static func expectedDelay(fps: Double) -> Double {
        1 / min(max(fps, 0.01), CaptureRate.maximum) + latency
    }

    init(_ decoder: FrameDecoder) {
        self.decoder = decoder
        width = decoder.info.width
        height = decoder.info.height
        let count = width * height
        shown = .allocate(capacity: count)
        pixels = UnsafeMutableRawPointer(shown).assumingMemoryBound(to: UInt8.self)
        held = .allocate(capacity: count)
        held.initialize(repeating: false, count: count)
        memcpy(shown, decoder.pixels, count * 4)
    }

    deinit {
        shown.deallocate()
        held.deallocate()
    }

    /// Whether ink is still waiting for its turn.
    var isHolding: Bool { !waiting.isEmpty }

    /// Takes in newly arrived tiles and lets out whatever is due, returning
    /// the parts of `pixels` that changed. The caller holds the store's lock.
    func advance(
        to now: Double, arrived rects: [DirtyRect], trail: [PenSample], fps: Double
    ) -> [DirtyRect] {
        let expected = Self.expectedDelay(fps: fps)
        delay = min(max(delay, expected), expected + Self.patience)
        // Never backwards: a delay that has just grown makes playback wait
        // rather than rewind.
        playhead = max(playhead, now - delay)

        var changes = release()
        if !rects.isEmpty {
            changes += absorb(rects, trail: trail, now: now, expected: expected)
        }
        return changes
    }

    // MARK: - Letting ink out

    private func release() -> [DirtyRect] {
        guard !waiting.isEmpty else { return [] }
        let tile = decoder.info.tileSize
        let target = UnsafeRawPointer(decoder.pixels).assumingMemoryBound(to: UInt32.self)
        var touched = Set<Int>()
        waiting.removeAll { time, index in
            guard time <= playhead else { return false }
            // The pixel as it is now, which may be newer than when it was put
            // aside.
            shown[index] = target[index]
            held[index] = false
            touched.insert(index / width / tile * decoder.info.tilesX + index % width / tile)
            return true
        }
        return touched.map { number in
            let x = number % decoder.info.tilesX * tile
            let y = number / decoder.info.tilesX * tile
            return DirtyRect(
                x: x, y: y, width: min(tile, width - x), height: min(tile, height - y))
        }
    }

    // MARK: - Taking ink in

    private func absorb(
        _ rects: [DirtyRect], trail: [PenSample], now: Double, expected: Double
    ) -> [DirtyRect] {
        let target = UnsafeRawPointer(decoder.pixels).assumingMemoryBound(to: UInt32.self)

        var changed: [Int] = []
        for rect in rects {
            for y in rect.y..<(rect.y + rect.height) {
                let row = y * width
                for index in (row + rect.x)..<(row + rect.x + rect.width)
                where target[index] != shown[index] && !held[index] {
                    changed.append(index)
                }
            }
            guard changed.count <= Self.mostInk else { return showEverything(rects) }
        }

        let segments = Self.segments(trail, since: now - expected - Self.patience)
        guard !segments.isEmpty else { return showEverything(rects) }

        let fresh = segments.filter {
            $0.end > newestInk - 0.02 && $0.start < now - Self.soonest
        }
        // Ink that only fits an older part of the path is the tablet touching
        // up what it drew before, so it is due already.
        let times = changed.map { index -> Double? in
            drawnAt(index, fresh) ?? (drawnAt(index, segments) == nil ? nil : -.infinity)
        }
        let ink = times.compactMap { $0 }
        // A menu opening under the pen also changes pixels next to it, but
        // mostly changes pixels that are not. None of that should trickle in.
        guard ink.count * 10 >= changed.count * 6 else { return showEverything(rects) }

        for (index, time) in zip(changed, times) {
            if let time, time > playhead {
                waiting.append((time, index))
                held[index] = true
            } else {
                shown[index] = target[index]
            }
        }
        adapt(to: ink, now: now, expected: expected)
        return rects
    }

    /// Gives up on holding anything: what arrived was not handwriting.
    private func showEverything(_ rects: [DirtyRect]) -> [DirtyRect] {
        if waiting.isEmpty {
            for rect in rects {
                for y in rect.y..<(rect.y + rect.height) {
                    let offset = y * decoder.bytesPerRow + rect.x * 4
                    memcpy(pixels + offset, decoder.pixels + offset, rect.width * 4)
                }
            }
            return rects
        }
        // Ink still waiting belongs to a page that may no longer be there.
        waiting.removeAll()
        held.update(repeating: false, count: width * height)
        memcpy(shown, decoder.pixels, width * height * 4)
        return [DirtyRect(x: 0, y: 0, width: width, height: height)]
    }

    /// Settles the delay on how late ink really is. Up at once, since ink that
    /// missed its turn is a visible jump, and back down only gradually.
    private func adapt(to ink: [Double], now: Double, expected: Double) {
        let sorted = ink.filter { $0 > -.infinity }.sorted()
        guard !sorted.isEmpty else { return }
        // Not the very first or last, which are as likely to be a pixel
        // matched to the wrong bit of the path.
        newestInk = max(newestInk, sorted[sorted.count * 9 / 10])
        let needed = now - sorted[sorted.count / 20] + 0.02
        delay = needed > delay
            ? min(needed, expected + Self.patience)
            : delay - (delay - max(needed, expected)) * 0.02
    }

    // MARK: - The pen's path

    /// A straight piece of the path, and when the pen was at either end.
    struct Segment {
        var x, y, dx, dy: Float
        var start, end: Double
    }

    static func segments(_ trail: [PenSample], since: Double) -> [Segment] {
        guard trail.count > 1 else { return [] }
        var result: [Segment] = []
        for (a, b) in zip(trail, trail.dropFirst()) {
            // One end on the glass is enough: the digitizer calls it touching
            // only past a pressure that ink starts a little before.
            guard b.time >= since, a.inRange, b.inRange, a.touching || b.touching else { continue }
            // Nothing is sent while the pen rests, so a long gap was a pause
            // and the movement all came at the end of it.
            let start = b.time - a.time > 0.05 ? b.time - 1.0 / 60 : a.time
            result.append(
                Segment(x: a.x, y: a.y, dx: b.x - a.x, dy: b.y - a.y, start: start, end: b.time))
        }
        return result
    }

    /// When the pen passed closest to a pixel, or nil if it never came near.
    private func drawnAt(_ index: Int, _ segments: [Segment]) -> Double? {
        let px = Float(index % width)
        let py = Float(index / width)
        var nearest = Self.reach * Self.reach
        var time: Double?
        for s in segments {
            let length = s.dx * s.dx + s.dy * s.dy
            let along = length > 0
                ? min(max(((px - s.x) * s.dx + (py - s.y) * s.dy) / length, 0), 1) : 0
            let ox = px - s.x - along * s.dx
            let oy = py - s.y - along * s.dy
            let distance = ox * ox + oy * oy
            if distance < nearest {
                nearest = distance
                time = s.start + (s.end - s.start) * Double(along)
            }
        }
        return time
    }

    /// Where the pen was at some moment, so the pointer can be shown where the
    /// ink has got to rather than running ahead of it.
    static func pen(at time: Double, in trail: [PenSample]) -> PenPointer? {
        guard let after = trail.firstIndex(where: { $0.time > time }) else {
            return trail.last.flatMap(pointer)
        }
        guard after > 0 else { return nil }
        let a = trail[after - 1]
        let b = trail[after]
        guard a.inRange else { return nil }
        guard b.inRange, b.time - a.time < 0.05 else { return pointer(a) }
        let t = Float((time - a.time) / (b.time - a.time))
        return PenPointer(
            x: Int((a.x + (b.x - a.x) * t).rounded()), y: Int((a.y + (b.y - a.y) * t).rounded()),
            touching: a.touching)
    }

    private static func pointer(_ s: PenSample) -> PenPointer? {
        s.inRange ? PenPointer(x: Int(s.x), y: Int(s.y), touching: s.touching) : nil
    }
}
