// Draws the app icon and writes an .icns (or a .png, for previewing).
// Usage: swift make_icon.swift <output.icns|output.png>
//
// The icon is a reMarkable page — paper white, faint grid, one confident ink
// stroke — floating on graphite, with a second, ghosted copy behind it: the
// page and its mirror. Everything is drawn at a 1024 design size and scaled,
// with the finer touches dropped at small sizes where they would only turn to
// mud.
import AppKit
import Foundation

let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"

// MARK: - Geometry helpers

/// macOS icons are a superellipse, not a plain rounded rectangle. The straight
/// edges flow into the corners continuously, which is what stops the shape
/// looking like a generic rounded square next to Apple's own icons.
func squircle(in rect: CGRect, exponent: Double = 5.6) -> CGPath {
    let path = CGMutablePath()
    let a = Double(rect.width) / 2, b = Double(rect.height) / 2
    let cx = Double(rect.midX), cy = Double(rect.midY)
    let steps = 720

    for i in 0...steps {
        let t = Double(i) / Double(steps) * 2 * .pi
        let ct = cos(t), st = sin(t)
        let x = cx + a * pow(abs(ct), 2 / exponent) * (ct < 0 ? -1 : 1)
        let y = cy + b * pow(abs(st), 2 / exponent) * (st < 0 ? -1 : 1)
        let point = CGPoint(x: x, y: y)
        i == 0 ? path.move(to: point) : path.addLine(to: point)
    }
    path.closeSubpath()
    return path
}

func cubic(_ p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ p3: CGPoint, _ t: CGFloat) -> CGPoint {
    let mt = 1 - t
    let (a, b, c, d) = (mt * mt * mt, 3 * mt * mt * t, 3 * mt * t * t, t * t * t)
    return CGPoint(
        x: a * p0.x + b * c1.x + c * c2.x + d * p3.x,
        y: a * p0.y + b * c1.y + c * c2.y + d * p3.y)
}

/// Draws a curve whose width varies along its length, so the ink has the
/// tapered entry and exit of a real pen stroke rather than a uniform pipe.
/// Built from many short round-capped segments, which is cheap and reads as
/// perfectly smooth at every size we render.
func inkStroke(
    _ ctx: CGContext, from p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, to p3: CGPoint,
    maxWidth: CGFloat, color: CGColor, segments: Int = 96
) {
    ctx.setStrokeColor(color)
    ctx.setLineCap(.round)

    var previous = cubic(p0, c1, c2, p3, 0)
    for i in 1...segments {
        let t = CGFloat(i) / CGFloat(segments)
        let point = cubic(p0, c1, c2, p3, t)

        // Thin at both ends, fullest around the middle.
        let taper = sin(t * .pi)
        let width = max(maxWidth * (0.25 + 0.75 * taper), 0.7)

        ctx.setLineWidth(width)
        ctx.beginPath()
        ctx.move(to: previous)
        ctx.addLine(to: point)
        ctx.strokePath()
        previous = point
    }
}

func gradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray,
        locations: locations)!
}

func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(red: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

// MARK: - The icon

func drawIcon(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Everything below is expressed at a 1024 design size.
    let s = size / 1024
    func p(_ v: CGFloat) -> CGFloat { v * s }

    // Detail budget: below these sizes the fine work only muddies the image.
    let showGrid = size >= 128
    let showGhost = size >= 64
    let showAccent = size >= 48

    // 1. Body. Apple leaves a margin around the art inside the 1024 canvas.
    let body = CGRect(x: p(100), y: p(100), width: p(824), height: p(824))
    let shape = squircle(in: body)

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    ctx.drawLinearGradient(
        gradient([rgb(62, 68, 77), rgb(38, 42, 48), rgb(22, 25, 29)], [0, 0.55, 1]),
        start: CGPoint(x: body.midX, y: body.maxY),
        end: CGPoint(x: body.midX, y: body.minY), options: [])

    // A soft light source above and behind the page, so the graphite is not flat.
    ctx.drawRadialGradient(
        gradient([rgb(255, 255, 255, 0.13), rgb(255, 255, 255, 0)], [0, 1]),
        startCenter: CGPoint(x: body.midX, y: body.maxY - p(90)), startRadius: 0,
        endCenter: CGPoint(x: body.midX, y: body.maxY - p(90)), endRadius: p(560),
        options: [])
    ctx.restoreGState()

    // 2. The mirrored copy, sitting behind and offset — the app in one glance.
    let page = CGRect(x: p(296), y: p(222), width: p(432), height: p(576))
    if showGhost {
        let ghost = page.offsetBy(dx: p(34), dy: p(30))
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        ctx.addPath(
            CGPath(
                roundedRect: ghost, cornerWidth: p(20), cornerHeight: p(20), transform: nil))
        ctx.setFillColor(rgb(255, 255, 255, 0.10))
        ctx.fillPath()
        ctx.addPath(
            CGPath(
                roundedRect: ghost, cornerWidth: p(20), cornerHeight: p(20), transform: nil))
        ctx.setStrokeColor(rgb(255, 255, 255, 0.16))
        ctx.setLineWidth(max(p(2), 0.75))
        ctx.strokePath()
        ctx.restoreGState()
    }

    // 3. The page itself, lifted off the background by a soft shadow.
    let pagePath = CGPath(
        roundedRect: page, cornerWidth: p(22), cornerHeight: p(22), transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: p(-14)), blur: p(38), color: rgb(0, 0, 0, 0.55))
    ctx.addPath(pagePath)
    ctx.setFillColor(rgb(250, 248, 244))
    ctx.fillPath()
    ctx.restoreGState()

    // Paper is not pure white and not evenly lit.
    ctx.saveGState()
    ctx.addPath(pagePath)
    ctx.clip()
    ctx.drawLinearGradient(
        gradient([rgb(252, 251, 248), rgb(236, 233, 226)], [0, 1]),
        start: CGPoint(x: page.midX, y: page.maxY),
        end: CGPoint(x: page.midX, y: page.minY), options: [])

    // 4. The faint grid of a reMarkable notebook.
    if showGrid {
        ctx.setStrokeColor(rgb(30, 40, 60, 0.07))
        ctx.setLineWidth(max(p(2), 0.5))
        let spacing = p(46)
        var x = page.minX + spacing
        while x < page.maxX {
            ctx.move(to: CGPoint(x: x, y: page.minY))
            ctx.addLine(to: CGPoint(x: x, y: page.maxY))
            x += spacing
        }
        var y = page.minY + spacing
        while y < page.maxY {
            ctx.move(to: CGPoint(x: page.minX, y: y))
            ctx.addLine(to: CGPoint(x: page.maxX, y: y))
            y += spacing
        }
        ctx.strokePath()
    }

    // 5. The handwriting. Page-relative so the composition holds at any size.
    func at(_ fx: CGFloat, _ fy: CGFloat) -> CGPoint {
        CGPoint(x: page.minX + page.width * fx, y: page.minY + page.height * fy)
    }
    let ink = rgb(26, 28, 32)
    let nib = p(26)

    // Two shorter marks above the hero stroke, so the page reads as a page of
    // notes rather than a single squiggle. Fine enough to drop at small sizes.
    if showGrid {
        inkStroke(
            ctx, from: at(0.17, 0.80), at(0.32, 0.845), at(0.46, 0.775), to: at(0.62, 0.815),
            maxWidth: p(11), color: rgb(26, 28, 32, 0.75), segments: 48)
        inkStroke(
            ctx, from: at(0.17, 0.70), at(0.36, 0.745), at(0.55, 0.675), to: at(0.78, 0.715),
            maxWidth: p(11), color: rgb(26, 28, 32, 0.75), segments: 48)
    }

    inkStroke(
        ctx, from: at(0.14, 0.46), at(0.28, 0.80), at(0.40, 0.24), to: at(0.52, 0.54),
        maxWidth: nib, color: ink)
    inkStroke(
        ctx, from: at(0.52, 0.54), at(0.63, 0.78), at(0.72, 0.30), to: at(0.87, 0.60),
        maxWidth: nib, color: ink)

    if showAccent {
        // One deliberate mark in red, the way you'd underline something.
        inkStroke(
            ctx, from: at(0.20, 0.30), at(0.38, 0.345), at(0.52, 0.275), to: at(0.68, 0.315),
            maxWidth: p(15), color: rgb(214, 66, 50), segments: 48)
    }

    // A last, trailing line to close the composition, so the page doesn't run
    // out of ink two thirds of the way down.
    if showGrid {
        inkStroke(
            ctx, from: at(0.17, 0.18), at(0.29, 0.222), at(0.40, 0.152), to: at(0.53, 0.192),
            maxWidth: p(11), color: rgb(26, 28, 32, 0.62), segments: 48)
    }

    // A crisp top edge sells the page as a physical sheet.
    ctx.setStrokeColor(rgb(255, 255, 255, 0.85))
    ctx.setLineWidth(max(p(3), 0.5))
    ctx.move(to: CGPoint(x: page.minX + p(24), y: page.maxY - p(1.5)))
    ctx.addLine(to: CGPoint(x: page.maxX - p(24), y: page.maxY - p(1.5)))
    ctx.strokePath()
    ctx.restoreGState()

    // 6. A rim light around the whole body, so it has an edge against dark
    //    wallpaper as well as light.
    ctx.addPath(shape)
    ctx.setStrokeColor(rgb(255, 255, 255, 0.10))
    ctx.setLineWidth(max(p(3), 0.6))
    ctx.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

// MARK: - Output

func png(_ rep: NSBitmapImageRep) -> Data { rep.representation(using: .png, properties: [:])! }

if outputPath.hasSuffix(".png") {
    try! png(drawIcon(size: 1024)).write(to: URL(fileURLWithPath: outputPath))
    print("wrote \(outputPath)")
    exit(0)
}

let iconset = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("RmMirror-\(UUID().uuidString).iconset")
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let variants: [(name: String, pixels: CGFloat)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

for variant in variants {
    try! png(drawIcon(size: variant.pixels))
        .write(to: iconset.appendingPathComponent("\(variant.name).png"))
}

let convert = Process()
convert.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
convert.arguments = ["-c", "icns", iconset.path, "-o", outputPath]
try! convert.run()
convert.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)

guard convert.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed\n".utf8))
    exit(1)
}
print("wrote \(outputPath)")
