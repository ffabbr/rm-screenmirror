import Metal
import MetalKit
import QuartzCore

/// Draws the mirrored screen, uploading only the tiles that changed.
///
/// The shader is compiled from source at runtime rather than shipped as a
/// .metal file, because SwiftPM's handling of Metal sources in a resource
/// bundle is inconsistent across toolchains. It costs a few milliseconds once.
final class MirrorRenderer: NSObject, MTKViewDelegate {
    private let store: FrameStore
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState?
    private var pointerPipeline: MTLRenderPipelineState?
    private var texture: MTLTexture?
    private var sampler: MTLSamplerState?

    /// Extra clockwise rotation in 90° steps, on top of the default needed to
    /// present the framebuffer upright.
    var rotationSteps: Int = 0

    /// Whether the pen's laser-pointer dot is drawn at all.
    var showsPointer = true

    /// How the page is drawn.
    var look: PageLook = .light

    /// Whether ink is played back smoothly, and the capture rate it is being
    /// played back from.
    var smoothsStrokes = false
    var captureFPS = CaptureRate.maximum

    private var smoother: StrokeSmoother?

    init?(store: FrameStore) {
        guard let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue()
        else { return nil }
        self.store = store
        self.device = device
        self.queue = queue
        super.init()

        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
            let vertexFunction = library.makeFunction(name: "mirror_vertex"),
            let fragmentFunction = library.makeFunction(name: "mirror_fragment"),
            let pointerVertex = library.makeFunction(name: "pointer_vertex"),
            let pointerFragment = library.makeFunction(name: "pointer_fragment")
        else { return nil }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try? device.makeRenderPipelineState(descriptor: descriptor)

        // The pointer is blended over the page, premultiplied, so its glow
        // tints the handwriting underneath rather than covering it.
        let pointer = MTLRenderPipelineDescriptor()
        pointer.vertexFunction = pointerVertex
        pointer.fragmentFunction = pointerFragment
        let attachment = pointer.colorAttachments[0]!
        attachment.pixelFormat = .bgra8Unorm
        attachment.isBlendingEnabled = true
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pointerPipeline = try? device.makeRenderPipelineState(descriptor: pointer)

        let samplerDescriptor = MTLSamplerDescriptor()
        // Linear filtering: the tablet is 1404×1872, usually shown smaller, and
        // nearest-neighbour downscaling makes handwriting look ragged.
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        sampler = device.makeSamplerState(descriptor: samplerDescriptor)
    }

    var metalDevice: MTLDevice { device }

    private func ensureTexture(_ info: StreamInfo) {
        if let texture, texture.width == info.width, texture.height == info.height { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: info.width, height: info.height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        texture = device.makeTexture(descriptor: descriptor)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        uploadPendingTiles()

        guard let pipeline, let texture, let sampler,
            let drawable = view.currentDrawable,
            let descriptor = view.currentRenderPassDescriptor,
            let buffer = queue.makeCommandBuffer(),
            let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor)
        else { return }

        var transform = fitTransform(
            imageWidth: texture.width, imageHeight: texture.height,
            viewSize: view.drawableSize)

        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&transform, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        var steps = Int32(rotationSteps & 3)
        encoder.setVertexBytes(&steps, length: MemoryLayout<Int32>.size, index: 1)
        var theme = themeUniforms(viewSize: view.bounds.size, drawableSize: view.drawableSize)
        encoder.setFragmentBytes(&theme, length: MemoryLayout<ThemeUniforms>.size, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        let pen = showsPointer ? shownPen() : nil
        if let pen, let pointerPipeline {
            drawPointer(
                at: advancePointer(toward: pen), touching: pen.touching, encoder: encoder,
                pipeline: pointerPipeline, fit: transform,
                imageWidth: texture.width, imageHeight: texture.height,
                viewSize: view.bounds.size)
        } else {
            pointerPosition = nil
        }
        encoder.endEncoding()

        buffer.present(drawable)
        buffer.commit()

        let pointerMoving = pen != nil && pointerPosition != pointerTarget
        drawContinuously(pointerMoving || isPlayingBack, view)
    }

    /// Mirrors `Theme` in the shader, where everything is a float4 so that the
    /// two layouts cannot disagree about padding.
    private struct ThemeUniforms {
        /// The page, and in `w` which look to draw.
        var paper: SIMD4<Float>
        /// Halfway between page and ink: where gray ink and, faintly, the
        /// template's grid get their color.
        var mid: SIMD4<Float>
        var ink: SIMD4<Float>
        /// The view's size in points, and pixels per point.
        var view: SIMD4<Float>
    }

    private func themeUniforms(viewSize: CGSize, drawableSize: CGSize) -> ThemeUniforms {
        let view = SIMD4<Float>(
            Float(viewSize.width), Float(viewSize.height),
            Float(drawableSize.width / max(viewSize.width, 1)), 0)

        switch look {
        case .light:
            return ThemeUniforms(
                paper: SIMD4(1, 1, 1, 0), mid: SIMD4(0.5, 0.5, 0.5, 1),
                ink: SIMD4(0, 0, 0, 1), view: view)
        case .dark:
            return ThemeUniforms(
                paper: SIMD4(0.11, 0.11, 0.11, 1), mid: SIMD4(0.54, 0.54, 0.54, 1),
                ink: SIMD4(0.97, 0.97, 0.97, 1), view: view)
        case .christmas:
            return ThemeUniforms(
                paper: SIMD4(0.03, 0.19, 0.14, 2), mid: SIMD4(0.56, 0.52, 0.34, 1),
                ink: SIMD4(1, 0.98, 0.94, 1), view: view)
        }
    }

    /// Where the dot is drawn, in image pixels. It chases the pen rather than
    /// jumping to it: reports arrive at up to 60 Hz, quantised to whole
    /// framebuffer pixels, and drawn as-is the dot visibly steps and jitters.
    private var pointerPosition: SIMD2<Float>?
    private var pointerTarget: SIMD2<Float>?
    private var pointerTime: CFTimeInterval = 0

    /// Time constant of the chase. Long enough to hide the steps between
    /// reports, short enough that the dot does not trail behind a moving pen.
    private static let pointerSmoothing: Double = 0.035

    private func advancePointer(toward pen: PenPointer) -> SIMD2<Float> {
        let now = CACurrentMediaTime()
        // Capped, so the first step after an idle spell eases in rather than
        // treating the whole gap as time already spent catching up.
        let elapsed = min(now - pointerTime, 1.0 / 30)
        pointerTime = now

        let target = SIMD2<Float>(Float(pen.x), Float(pen.y))
        pointerTarget = target
        // A pen arriving in range appears where it is, not sliding in from
        // wherever it last left.
        guard let current = pointerPosition else {
            pointerPosition = target
            return target
        }
        let step = Float(1 - exp(-elapsed / Self.pointerSmoothing))
        var next = current + (target - current) * step
        if simd_length(target - next) < 0.2 { next = target }
        pointerPosition = next
        return next
    }

    /// The view normally draws only when told to. While something is moving it
    /// has to keep drawing by itself instead, then go back to idle.
    private func drawContinuously(_ on: Bool, _ view: MTKView) {
        // MTKView calls draw(in:) on the main thread in both of its modes;
        // the delegate protocol just does not say so.
        MainActor.assumeIsolated {
            guard view.isPaused == on else { return }
            view.isPaused = !on
            view.enableSetNeedsDisplay = !on
        }
    }

    /// Outer radius of the pointer's glow, in points. The solid dot is a third
    /// of it: big enough to find at a glance on a small window, small enough
    /// not to hide the word being pointed at.
    private static let pointerRadius: Float = 15

    /// Places the laser-pointer dot over the pen's position in the image.
    ///
    /// The image quad maps clip-space corners to texture coordinates by
    /// rotating them `rotationSteps` times; this runs that backwards, from the
    /// pen's texture coordinate to where it lands on screen.
    private func drawPointer(
        at position: SIMD2<Float>, touching: Bool, encoder: MTLRenderCommandEncoder,
        pipeline: MTLRenderPipelineState,
        fit: SIMD4<Float>, imageWidth: Int, imageHeight: Int, viewSize: CGSize
    ) {
        guard viewSize.width > 0, viewSize.height > 0 else { return }
        var uv = (position + 0.5) / SIMD2(Float(imageWidth), Float(imageHeight))
        // Inverse of the shader's uv = (uv.y, 1 - uv.x).
        for _ in 0..<(rotationSteps & 3) {
            uv = SIMD2(1 - uv.y, uv.x)
        }
        let center = SIMD2<Float>((uv.x * 2 - 1) * fit.x, (1 - uv.y * 2) * fit.y)
        let radius = SIMD2<Float>(
            Self.pointerRadius * 2 / Float(viewSize.width),
            Self.pointerRadius * 2 / Float(viewSize.height))
        // Drawing is already visible as ink, so the dot backs off to a glint
        // that marks the nib without sitting on top of the stroke.
        var shape = SIMD4<Float>(center.x, center.y, radius.x, radius.y)
        var strength: Float = touching ? 0.5 : 1

        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&shape, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        encoder.setFragmentBytes(&strength, length: MemoryLayout<Float>.size, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    /// Copies just the changed tiles into the texture. A full frame is 10.5 MB;
    /// a frame of handwriting is usually a few tiles.
    private func uploadPendingTiles() {
        store.drain { decoder, rects in
            // Nothing to show until a first frame, and an empty texture would
            // show as black.
            if rects.isEmpty && texture == nil { return }
            ensureTexture(decoder.info)

            guard smoothsStrokes else {
                // Anything still being held back has to come out.
                let wasSmoothing = smoother?.decoder === decoder
                smoother = nil
                let whole = DirtyRect(
                    x: 0, y: 0, width: decoder.info.width, height: decoder.info.height)
                upload(wasSmoothing ? [whole] : rects, from: decoder.pixels, decoder.bytesPerRow)
                return
            }

            if let smoother, smoother.decoder === decoder {
                let now = CACurrentMediaTime()
                let changes = smoother.advance(
                    to: now, arrived: rects, trail: rects.isEmpty ? [] : recentTrail(now),
                    fps: captureFPS)
                upload(changes, from: smoother.pixels, decoder.bytesPerRow)
            } else {
                // Starts out as a copy of the screen, so there is nothing to
                // hold back yet.
                let fresh = StrokeSmoother(decoder)
                smoother = fresh
                upload(rects, from: fresh.pixels, decoder.bytesPerRow)
            }
        }
    }

    private func upload(
        _ rects: [DirtyRect], from pixels: UnsafeMutablePointer<UInt8>, _ bytesPerRow: Int
    ) {
        guard let texture else { return }
        for rect in rects {
            let region = MTLRegionMake2D(rect.x, rect.y, rect.width, rect.height)
            texture.replace(
                region: region, mipmapLevel: 0,
                withBytes: pixels + rect.y * bytesPerRow + rect.x * 4, bytesPerRow: bytesPerRow)
        }
    }

    /// As much of the pen's path as ink arriving now could have come from.
    private func recentTrail(_ now: Double) -> [PenSample] {
        store.trail(since: now - StrokeSmoother.expectedDelay(fps: captureFPS) - 1)
    }

    /// The longest the pointer is kept waiting for the ink. Past this it is no
    /// use for pointing at things, so it goes on ahead.
    private static let longestPointerDelay = 0.5

    /// The smoother, if the pointer is to keep pace with it.
    private var pointerPacer: StrokeSmoother? {
        guard let smoother, smoother.delay <= Self.longestPointerDelay else { return nil }
        return smoother
    }

    private func shownPen() -> PenPointer? {
        guard let pacer = pointerPacer else { return store.pen }
        // Aimed ahead by as much as the chase then falls behind, so that the
        // dot ends up where the ink does.
        let time = pacer.playhead + Self.pointerSmoothing
        return StrokeSmoother.pen(at: time, in: store.trail(since: time - 0.1))
    }

    /// Whether playback has anything left to show. The pen counts even before
    /// its ink gets here, so that the pointer can follow it.
    private var isPlayingBack: Bool {
        guard let smoother else { return false }
        if smoother.isHolding { return true }
        guard let pacer = pointerPacer, let last = store.trail(since: .infinity).last
        else { return false }
        return last.time > pacer.playhead - 0.1
    }

    /// Aspect-fit scale factors, accounting for the 90° rotations that swap
    /// the image's effective width and height.
    private func fitTransform(imageWidth: Int, imageHeight: Int, viewSize: CGSize)
        -> SIMD4<Float>
    {
        guard viewSize.width > 0, viewSize.height > 0 else { return .init(1, 1, 0, 0) }

        var w = Double(imageWidth)
        var h = Double(imageHeight)
        if rotationSteps & 1 == 1 { swap(&w, &h) }

        let scale = min(viewSize.width / w, viewSize.height / h)
        return SIMD4<Float>(
            Float(w * scale / viewSize.width), Float(h * scale / viewSize.height), 0, 0)
    }

    /// The natural size of the mirrored image at 1:1, in points.
    func nativeSize(for info: StreamInfo) -> CGSize {
        rotationSteps & 1 == 1
            ? CGSize(width: info.height, height: info.width)
            : CGSize(width: info.width, height: info.height)
    }

    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Varyings {
            float4 position [[position]];
            float2 uv;
        };

        // Full-window quad. `fit` preserves the aspect ratio by letting the
        // texture coordinates run past 0...1 in the margins, rather than by
        // shrinking the quad, so that a theme's backdrop carries on past the
        // page. Rotation is in 90-degree steps, and turning the coordinates
        // rather than the pixels keeps it free.
        vertex Varyings mirror_vertex(uint id [[vertex_id]],
                                      constant float4 &fit [[buffer(0)]],
                                      constant int &steps [[buffer(1)]]) {
            float2 corner = float2((id & 1) ? 1.0 : -1.0, (id & 2) ? 1.0 : -1.0);

            float2 page = corner / fit.xy;
            float2 uv = float2((page.x + 1.0) * 0.5, (1.0 - page.y) * 0.5);
            for (int i = 0; i < steps; i++) {
                uv = float2(uv.y, 1.0 - uv.x);
            }

            Varyings out;
            out.position = float4(corner, 0.0, 1.0);
            out.uv = uv;
            return out;
        }

        struct Theme {
            float4 paper;  // w: 0 as sent, 1 recolored, 2 christmas
            float4 mid;
            float4 ink;
            float4 view;   // width and height in points, pixels per point
        };

        static float2 hash2(float2 p) {
            float3 q = fract(p.xyx * float3(0.1031, 0.1030, 0.0973));
            q += dot(q, q.yzx + 33.33);
            return fract((q.xx + q.yz) * q.zy);
        }

        // How much of a point is covered by a row of fir trees. `up` is the
        // height above the row's ground, `size` a tree's width and height.
        static float firs(float x, float up, float2 size, float seed) {
            float cell = floor(x / size.x);
            float2 h = hash2(float2(cell, seed));
            float t = up / (size.y * (0.65 + 0.35 * h.x));
            if (t < 0.0 || t >= 1.0) return 0.0;
            // Three tiers, each flaring out again wider than the last one ended.
            float tier = floor(t * 3.0);
            float halfWidth = mix(0.40 - 0.09 * tier, 0.18 - 0.09 * tier, fract(t * 3.0));
            float off = abs((x / size.x - cell) - 0.5 - 0.12 * (h.y - 0.5)) - halfWidth;
            return smoothstep(0.5, -0.5, off * size.x);
        }

        // A winter night, used as the page itself so that handwriting is
        // always drawn over it. Everything stays well below the brightness of
        // the ink: legible first, festive second.
        static float3 winter_night(float3 base, float2 p, float2 size) {
            float3 color = base * mix(0.8, 1.2, p.y / size.y);
            float unit = clamp(size.y / 700.0, 0.75, 1.6);
            float up = size.y - p.y;

            // Two rows of firs, rooted in a drift that hides where they end.
            float drift = unit * (19.0 + 7.0 * sin(p.x * 0.009 / unit + 1.0));
            color = mix(color, float3(0.05, 0.27, 0.20),
                        firs(p.x + 17.0, up - drift + 3.0, unit * float2(38.0, 92.0), 3.0));
            color = mix(color, float3(0.02, 0.14, 0.105),
                        firs(p.x, up - drift + 3.0, unit * float2(58.0, 70.0), 7.0));
            color = mix(color, mix(float3(0.20, 0.40, 0.37), float3(0.13, 0.31, 0.27),
                                   saturate(1.0 - up / drift)),
                        smoothstep(0.5, -0.5, up - drift));

            // Fairy lights, swagged along the top. A whole number of swags, so
            // the string always ends at the corners.
            const float bulbs = 5.0;
            float swags = max(2.0, round(size.x / 180.0));
            float span = size.x / swags;
            float u = fract(p.x / span);
            float wire = 5.0 + 15.0 * 4.0 * u * (1.0 - u);
            color = mix(color, float3(0.01, 0.08, 0.06),
                        smoothstep(1.2, 0.2, abs(p.y - wire)));

            float index = floor(p.x / span * bulbs);
            float bulbU = fract((index + 0.5) / bulbs);
            float2 bulb = float2((index + 0.5) * span / bulbs,
                                 5.0 + 15.0 * 4.0 * bulbU * (1.0 - bulbU) + 6.5);
            float2 to = p - bulb;
            const float3 hues[4] = {
                float3(0.95, 0.22, 0.20), float3(1.0, 0.76, 0.28),
                float3(0.36, 0.86, 0.46), float3(0.38, 0.68, 1.0) };
            float3 hue = hues[int(index) & 3];
            // Some a little brighter than others, as if caught mid-twinkle.
            float lit = mix(0.6, 1.0, hash2(float2(index, 5.0)).x);
            // The glow dies out within half a gap, so only the nearest bulb
            // ever has to be looked at.
            float glow = saturate(1.0 - length(to) / (0.5 * span / bulbs));
            color += hue * 0.45 * glow * glow * lit;
            float shape = length(to / float2(3.2, 5.0));
            color = mix(color, mix(hue, float3(1.0), 0.45 * saturate(1.0 - shape * 1.4))
                                   * mix(0.8, 1.0, lit),
                        smoothstep(1.12, 0.88, shape));
            return saturate(color);
        }

        fragment float4 mirror_fragment(Varyings in [[stage_in]],
                                        constant Theme &theme [[buffer(0)]],
                                        texture2d<float> image [[texture(0)]],
                                        sampler s [[sampler(0)]]) {
            // Past the edge of the page is more blank page.
            bool onPage = all(in.uv >= 0.0) && all(in.uv <= 1.0);
            float3 sent = onPage ? image.sample(s, in.uv).rgb : float3(1.0);
            if (theme.paper.w < 0.5) return float4(sent, 1.0);

            float3 paper = theme.paper.rgb;
            if (theme.paper.w > 1.5) {
                paper = winter_night(paper, in.position.xy / theme.view.z,
                                     theme.view.xy);
            }
            // Recolor by brightness alone, then put back whatever color there
            // was. Inverting the channels instead would turn a yellow
            // highlight blue, and keeping its brightness would leave white
            // ink unreadable on it.
            float luma = dot(sent, float3(0.2126, 0.7152, 0.0722));
            float t = (1.0 - luma) * 2.0;
            float3 color = t < 1.0 ? mix(paper, theme.mid.rgb, t)
                                   : mix(theme.mid.rgb, theme.ink.rgb, t - 1.0);
            return float4(saturate(color + (sent - luma)), 1.0);
        }

        struct PointerVaryings {
            float4 position [[position]];
            float2 local;
        };

        // A square around the pen, with `local` running -1...1 across it.
        // `shape` is the centre and the half-size, both in clip space.
        vertex PointerVaryings pointer_vertex(uint id [[vertex_id]],
                                              constant float4 &shape [[buffer(0)]]) {
            float2 corner = float2((id & 1) ? 1.0 : -1.0, (id & 2) ? 1.0 : -1.0);
            PointerVaryings out;
            out.position = float4(shape.xy + corner * shape.zw, 0.0, 1.0);
            out.local = corner;
            return out;
        }

        // A solid red dot with a soft glow, premultiplied. The rim is
        // antialiased with the derivative so it stays crisp at any scale.
        fragment float4 pointer_fragment(PointerVaryings in [[stage_in]],
                                         constant float &strength [[buffer(0)]]) {
            float d = length(in.local);
            float edge = fwidth(d);
            float dot = 1.0 - smoothstep(0.33 - edge, 0.33 + edge, d);
            float glow = 0.45 * pow(saturate(1.0 - d), 2.0);
            float alpha = max(dot, glow) * strength;
            // A hot, slightly paler centre, the way a laser spot reads.
            float3 red = float3(1.0, 0.13, 0.08);
            float3 color = mix(red, float3(1.0, 0.75, 0.7), (1.0 - smoothstep(0.0, 0.2, d)) * dot);
            return float4(color * alpha, alpha);
        }
        """
}
