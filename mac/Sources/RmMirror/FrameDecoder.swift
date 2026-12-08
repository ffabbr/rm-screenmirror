import Compression
import Foundation

/// Geometry and format of the tablet's framebuffer, as announced once at the
/// start of the stream.
struct StreamInfo {
    enum PixelFormat: UInt8 {
        case gray16 = 0  // pre-3.24 firmware: landscape framebuffer
        case bgra = 1    // 3.24+ firmware: portrait, with color
    }

    let format: PixelFormat
    let width: Int
    let height: Int
    let tileSize: Int
    let flipped: Bool

    var tilesX: Int { (width + tileSize - 1) / tileSize }
    var tilesY: Int { (height + tileSize - 1) / tileSize }

    /// Length of the hello header on the wire.
    static let headerLength = 20

    init?(header: Data) {
        guard header.count >= Self.headerLength else { return nil }
        let bytes = [UInt8](header)
        guard bytes[0] == 0x52, bytes[1] == 0x4D, bytes[2] == 0x46, bytes[3] == 0x42 else {
            return nil  // not "RMFB"
        }
        guard bytes[4] == 2 else { return nil }  // protocol version
        guard let format = PixelFormat(rawValue: bytes[5]) else { return nil }

        func u32(_ offset: Int) -> Int {
            Int(UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24)
        }

        self.format = format
        self.width = u32(6)
        self.height = u32(10)
        self.tileSize = Int(UInt16(bytes[14]) | UInt16(bytes[15]) << 8)
        self.flipped = bytes[16] != 0

        guard width > 0, height > 0, tileSize > 0 else { return nil }
    }
}

/// One decoded update: which tile rectangles changed, so the renderer only has
/// to re-upload those.
struct DirtyRect {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

/// Turns wire frames into pixels in a BGRA buffer.
///
/// The tablet sends only changed 64×64 tiles, and collapses each one to a
/// single byte per pixel unless it genuinely carries color. This expands both
/// forms back into a full-size BGRA image that Metal can upload directly.
final class FrameDecoder {
    let info: StreamInfo

    /// Full-screen BGRA pixels. Only touched under the caller's lock.
    private(set) var pixels: UnsafeMutablePointer<UInt8>
    let bytesPerRow: Int

    private var scratch: UnsafeMutablePointer<UInt8>
    private var scratchCapacity: Int

    /// Maps framebuffer gray to the gray an LCD should show for it.
    ///
    /// The panel does not render gray linearly: templates draw their grid in
    /// 0xC0, one pixel wide, and on the e-ink that reads as a faint hairline,
    /// as it does in the tablet's own exports. Shown as-is on an LCD it is a
    /// strong mid-gray rule. So the upper half is bent toward white, 0xC0
    /// landing on 0xE0, while everything at or below 0x80 — ink, and the gray
    /// pen — passes through unchanged. The curve is 1 − (1 − t)², whose slope
    /// is 2 at the knee and 0 at white, so it is monotonic and paper stays
    /// paper.
    private static let toneCurve: [UInt8] = (0...255).map { v in
        let knee = 128.0
        guard Double(v) > knee else { return UInt8(v) }
        let t = (Double(v) - knee) / (255 - knee)
        let lifted = 1 - (1 - t) * (1 - t)
        return UInt8((knee + lifted * (255 - knee)).rounded())
    }

    init(info: StreamInfo) {
        self.info = info
        self.bytesPerRow = info.width * 4
        let count = bytesPerRow * info.height
        pixels = .allocate(capacity: count)
        // Start white rather than black: an e-ink page is mostly paper, so a
        // white window is far less jarring before the first frame lands.
        pixels.initialize(repeating: 0xFF, count: count)

        scratchCapacity = 1 << 20
        scratch = .allocate(capacity: scratchCapacity)
    }

    deinit {
        pixels.deallocate()
        scratch.deallocate()
    }

    enum DecodeError: Error {
        case truncated
        case decompressionFailed
        case badTile
    }

    /// Decodes one frame body (already stripped of its 9-byte length header)
    /// into `pixels`, returning the rectangles that changed.
    func decode(body: Data, compressed: Bool, rawLength: Int) throws -> [DirtyRect] {
        let payload: UnsafeMutablePointer<UInt8>
        let payloadCount: Int

        if compressed {
            ensureScratch(rawLength)
            let written = body.withUnsafeBytes { src -> Int in
                guard let base = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    scratch, rawLength, base, body.count, nil, COMPRESSION_LZ4_RAW)
            }
            guard written == rawLength else { throw DecodeError.decompressionFailed }
            payload = scratch
            payloadCount = written
        } else {
            ensureScratch(body.count)
            body.withUnsafeBytes { src in
                if let base = src.bindMemory(to: UInt8.self).baseAddress {
                    scratch.update(from: base, count: body.count)
                }
            }
            payload = scratch
            payloadCount = body.count
        }

        return try scatter(payload: payload, count: payloadCount)
    }

    private func ensureScratch(_ needed: Int) {
        guard needed > scratchCapacity else { return }
        scratch.deallocate()
        scratchCapacity = needed
        scratch = .allocate(capacity: needed)
    }

    /// Walks the tile records and writes each one into the full-size image.
    private func scatter(payload: UnsafeMutablePointer<UInt8>, count: Int) throws -> [DirtyRect] {
        guard count >= 2 else { throw DecodeError.truncated }
        let tileCount = Int(UInt16(payload[0]) | UInt16(payload[1]) << 8)

        var offset = 2
        var rects: [DirtyRect] = []
        rects.reserveCapacity(tileCount)

        for _ in 0..<tileCount {
            guard offset + 3 <= count else { throw DecodeError.truncated }
            let index = Int(UInt16(payload[offset]) | UInt16(payload[offset + 1]) << 8)
            let kind = payload[offset + 2]
            offset += 3

            guard index < info.tilesX * info.tilesY else { throw DecodeError.badTile }
            let tx = index % info.tilesX
            let ty = index / info.tilesX
            let x0 = tx * info.tileSize
            let y0 = ty * info.tileSize
            let w = min(info.tileSize, info.width - x0)
            let h = min(info.tileSize, info.height - y0)

            let bytesPerPixel = (kind == 1) ? 3 : 1
            let needed = w * h * bytesPerPixel
            guard offset + needed <= count else { throw DecodeError.truncated }

            writeTile(
                source: payload + offset, x0: x0, y0: y0, w: w, h: h,
                sourceBytesPerPixel: bytesPerPixel)
            offset += needed

            rects.append(DirtyRect(x: x0, y: y0, width: w, height: h))
        }
        return rects
    }

    private func writeTile(
        source: UnsafeMutablePointer<UInt8>, x0: Int, y0: Int, w: Int, h: Int,
        sourceBytesPerPixel: Int
    ) {
        Self.toneCurve.withUnsafeBufferPointer { curve in
            for row in 0..<h {
                let src = source + row * w * sourceBytesPerPixel
                let dst = pixels + (y0 + row) * bytesPerRow + x0 * 4
                if sourceBytesPerPixel == 1 {
                    // Grayscale: one byte splats across B, G and R.
                    for col in 0..<w {
                        let v = curve[Int(src[col])]
                        let d = dst + col * 4
                        d[0] = v
                        d[1] = v
                        d[2] = v
                        d[3] = 0xFF
                    }
                } else {
                    // Only neutral pixels take the curve. A tile with a highlighter
                    // stroke still has grid lines in it, and they must match the
                    // gray tiles beside them, but bending each channel of a color
                    // separately would shift its hue.
                    for col in 0..<w {
                        let s = src + col * 3
                        let d = dst + col * 4
                        if s[0] == s[1] && s[1] == s[2] {
                            let v = curve[Int(s[0])]
                            d[0] = v
                            d[1] = v
                            d[2] = v
                        } else {
                            d[0] = s[0]
                            d[1] = s[1]
                            d[2] = s[2]
                        }
                        d[3] = 0xFF
                    }
                }
            }
        }
    }
}
