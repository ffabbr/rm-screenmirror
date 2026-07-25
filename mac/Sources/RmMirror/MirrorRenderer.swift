import Metal
import MetalKit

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
    private var texture: MTLTexture?
    private var sampler: MTLSamplerState?

    /// Extra clockwise rotation in 90° steps, on top of the default needed to
    /// present the framebuffer upright.
    var rotationSteps: Int = 0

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
            let fragmentFunction = library.makeFunction(name: "mirror_fragment")
        else { return nil }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try? device.makeRenderPipelineState(descriptor: descriptor)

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
        encoder.endEncoding()

        buffer.present(drawable)
        buffer.commit()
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
        """
}
