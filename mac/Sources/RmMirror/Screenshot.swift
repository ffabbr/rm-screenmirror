import AppKit
import CoreGraphics

/// Turning the mirrored screen into something the rest of the Mac can paste.
///
/// The image is built from the decoded pixels rather than from the Metal view.
/// Those are exactly what the tablet sent — full 1404×1872, unscaled — where
/// the view is fitted to whatever size the window happens to be and padded out
/// with background. A screenshot should be the tablet's screen, not a picture
/// of our window.
enum Screenshot {
    /// Wraps a BGRA pixel buffer in a CGImage, copying it: the buffer belongs
    /// to the decoder and keeps changing.
    static func image(
        fromBGRA pixels: UnsafePointer<UInt8>, bytesPerRow: Int, width: Int, height: Int
    ) -> CGImage? {
        let data = Data(bytes: pixels, count: bytesPerRow * height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }

        // The decoder writes B, G, R, then a byte of alpha it always sets to
        // opaque. Reading it back as 32-bit little-endian with the alpha
        // skipped is that same layout, and skipping rather than trusting the
        // alpha keeps premultiplication out of the picture entirely.
        let bitmapInfo: CGBitmapInfo = [
            .byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue),
        ]

        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Turns an image a quarter-turn clockwise `steps` times, matching what the
    /// window is showing.
    static func rotatedClockwise(_ image: CGImage, steps: Int) -> CGImage? {
        let steps = steps & 3
        guard steps != 0 else { return image }

        let width = image.width
        let height = image.height
        let (outWidth, outHeight) = steps & 1 == 1 ? (height, width) : (width, height)

        guard
            let context = CGContext(
                data: nil, width: outWidth, height: outHeight,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.noneSkipFirst.rawValue)
        else { return nil }

        // Core Graphics' y axis points up, so a turn that reads as clockwise on
        // screen is a negative angle here.
        context.translateBy(x: CGFloat(outWidth) / 2, y: CGFloat(outHeight) / 2)
        context.rotate(by: -CGFloat(steps) * .pi / 2)
        context.draw(
            image,
            in: CGRect(
                x: -CGFloat(width) / 2, y: -CGFloat(height) / 2,
                width: CGFloat(width), height: CGFloat(height)))

        return context.makeImage()
    }

    /// Puts an image on the general pasteboard, as PNG and as TIFF.
    ///
    /// Two flavours because apps differ in what they will take: PNG first,
    /// since it is what anything modern prefers and is a fraction of the size,
    /// with TIFF behind it for the older paste targets that only know that one.
    @discardableResult
    static func copyToPasteboard(_ image: CGImage) -> Bool {
        let representation = NSBitmapImageRep(cgImage: image)
        guard let png = representation.representation(using: .png, properties: [:]) else {
            return false
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        if let tiff = representation.tiffRepresentation {
            pasteboard.setData(tiff, forType: .tiff)
        }
        return true
    }
}
