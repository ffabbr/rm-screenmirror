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
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        let pen = showsPointer ? store.pen : nil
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

        drawContinuously(pen != nil && pointerPosition != pointerTarget, view)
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

    /// The view normally draws only when told to. While the dot is still
    /// settling it has to draw every refresh instead, then go back to idle.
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
            ensureTexture(decoder.info)
            guard let texture else { return }
            for rect in rects {
                let region = MTLRegionMake2D(rect.x, rect.y, rect.width, rect.height)
                let origin = decoder.pixels + rect.y * decoder.bytesPerRow + rect.x * 4
                texture.replace(
                    region: region, mipmapLevel: 0, withBytes: origin,
                    bytesPerRow: decoder.bytesPerRow)
            }
        }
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

        // Full-screen quad, scaled to preserve aspect ratio and rotated in
        // 90-degree steps. Rotating the texture coordinates rather than the
        // pixels keeps this free.
        vertex Varyings mirror_vertex(uint id [[vertex_id]],
                                      constant float4 &fit [[buffer(0)]],
                                      constant int &steps [[buffer(1)]]) {
            float2 corner = float2((id & 1) ? 1.0 : -1.0, (id & 2) ? 1.0 : -1.0);

            float2 uv = float2((corner.x + 1.0) * 0.5, (1.0 - corner.y) * 0.5);
            for (int i = 0; i < steps; i++) {
                uv = float2(uv.y, 1.0 - uv.x);
            }

            Varyings out;
            out.position = float4(corner.x * fit.x, corner.y * fit.y, 0.0, 1.0);
            out.uv = uv;
            return out;
        }

        fragment float4 mirror_fragment(Varyings in [[stage_in]],
                                        texture2d<float> image [[texture(0)]],
                                        sampler s [[sampler(0)]]) {
            return image.sample(s, in.uv);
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
