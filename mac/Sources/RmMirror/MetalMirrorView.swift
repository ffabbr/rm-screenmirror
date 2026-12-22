import MetalKit
import SwiftUI

/// Hosts the Metal view and repaints only when a frame actually arrives.
struct MetalMirrorView: NSViewRepresentable {
    let session: MirrorSession
    let rotationSteps: Int
    let showsPointer: Bool
    let look: PageLook
    let smoothsStrokes: Bool
    let captureFPS: Double

    func makeCoordinator() -> MirrorRenderer? {
        MirrorRenderer(store: session.store)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        guard let renderer = context.coordinator else { return view }

        view.device = renderer.device
        view.delegate = renderer
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(1, 1, 1, 1)
        // Draw on demand rather than at 60 Hz: the tablet sends at most ~16
        // frames a second, and often none at all.
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        // Only used while the pen pointer or a stroke is moving, when it runs
        // unpaused; asking for 120 lets ProMotion displays use it.
        view.preferredFramesPerSecond = 120
        session.onFrame = { [weak view] in
            view?.needsDisplay = true
        }
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        guard let renderer = context.coordinator else { return }
        renderer.rotationSteps = rotationSteps
        renderer.showsPointer = showsPointer
        renderer.look = look
        renderer.smoothsStrokes = smoothsStrokes
        renderer.captureFPS = captureFPS
        view.needsDisplay = true
    }
}
