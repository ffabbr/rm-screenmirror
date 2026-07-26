import AppKit
import Combine
import MetalKit
import SwiftUI

@main
struct RmMirrorApp: App {
    @State private var session = MirrorSession()

    var body: some Scene {
        // Not just "reMarkable": the official desktop app uses that, and two
        // identically titled windows are needlessly confusing.
        Window("reMarkable Mirror", id: "mirror") {
            MirrorWindow(session: session)
                // Roughly the tablet's own 3:4, small enough to tuck beside
                // something else but still large enough to read handwriting.
                .frame(minWidth: 460, minHeight: 620)
                .onAppear { session.start() }
        }
        .defaultSize(width: 540, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        // Gives the app-menu "Settings…" item and its ⌘, shortcut for free.
        Settings {
            SettingsView(session: session)
        }
    }
}

struct MirrorWindow: View {
    @Bindable var session: MirrorSession
    @State private var rotationSteps = 0
    @State private var alwaysOnTop = false
    @AppStorage(ToolbarRatePreference.key) private var wantsRateSlider = true
    @State private var isWideEnoughForRateSlider = true

    /// Window width below which the rate slider is dropped from the toolbar.
    /// Measured: at 480pt the title, slider and buttons no longer fit and
    /// AppKit collapses the lot behind an overflow chevron, which is worse
    /// than not offering the slider at all.
    private static let rateSliderMinimumWidth: CGFloat = 500

    var body: some View {
        MetalMirrorView(session: session, rotationSteps: rotationSteps)
            .overlay { statusOverlay }
            // Minimised, hidden, fully covered, or on another Space: in all of
            // those the tablet should stop working for us. Occlusion state
            // alone misses app-level hiding, so watch each route explicitly.
            .onReceive(visibilityEvents) { _ in
                session.isWindowVisible = Self.mirrorWindowIsVisible()
            }
            // Track the width so the toolbar can drop the slider once the bar
            // gets tight.
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onChange(of: proxy.size.width, initial: true) { _, width in
                            isWideEnoughForRateSlider = width >= Self.rateSliderMinimumWidth
                        }
                }
            }
            .toolbar {
                // Declared first so it sits left of the buttons, and kept in
                // its own group with a spacer after it so it reads as a
                // separate control rather than a fourth button. Settings keeps
                // its own copy either way, with room to explain what the rate
                // costs the tablet.
                if wantsRateSlider && isWideEnoughForRateSlider {
                    ToolbarItemGroup {
                        // No `step:`, even though this is a stepped control:
                        // that is what makes AppKit draw tick marks under the
                        // track, and they are too fussy for the toolbar. The
                        // binding rounds to a step anyway, so the knob still
                        // snaps — it just does it quietly.
                        Slider(value: $session.captureStep, in: CaptureRate.stepRange) {
                            Text("Update rate")
                        } minimumValueLabel: {
                            Image(systemName: "leaf")
                        } maximumValueLabel: {
                            Image(systemName: "hare")
                        }
                        .controlSize(.small)
                        .imageScale(.small)
                        .foregroundStyle(.secondary)
                        .frame(width: 160)
                        // Keeps the leaf and hare off the edge of the pill.
                        .padding(.horizontal, 8)
                        .help("Update rate: \(CaptureRate.describe(fps: session.maxFPS))")
                    }

                    // Only Tahoe draws toolbar items as grouped pills, and only
                    // there does anything need to break them apart.
                    if #available(macOS 26.0, *) {
                        ToolbarSpacer(.fixed)
                    }
                }

                ToolbarItemGroup {
                    Button {
                        rotationSteps = (rotationSteps + 1) & 3
                    } label: {
                        Label("Rotate", systemImage: "rotate.right")
                    }
                    .help("Rotate 90°")

                    Toggle(isOn: $alwaysOnTop) {
                        Label("Float", systemImage: "pin")
                    }
                    .help("Keep window in front")
                    .onChange(of: alwaysOnTop) { _, on in
                        for window in NSApplication.shared.windows {
                            window.level = on ? .floating : .normal
                        }
                    }
                }
            }
    }

    /// Every notification that can change whether the mirror is on screen.
    private var visibilityEvents: AnyPublisher<Notification, Never> {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
            NSApplication.didBecomeActiveNotification,
        ]
        return Publishers.MergeMany(names.map { center.publisher(for: $0) }).eraseToAnyPublisher()
    }

    static func mirrorWindowIsVisible() -> Bool {
        guard !NSApplication.shared.isHidden,
            let window = NSApplication.shared.windows.first(where: { $0.isMirrorWindow })
        else { return false }
        return !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch session.state {
        case .streaming:
            EmptyView()
        case .failed(let message):
            OverlayCard(systemImage: "exclamationmark.triangle", title: "Can't connect") {
                Text(message)
                Button("Try Again") { session.restart() }
                    .buttonStyle(.borderedProminent)
            }
        case .waitingForDevice:
            OverlayCard(systemImage: "cable.connector", title: "Waiting for reMarkable") {
                Text("Connect the tablet with a USB cable.")
            }
        case .connecting(let message):
            OverlayCard(systemImage: nil, title: message) {
                ProgressView().controlSize(.small)
            }
        case .idle:
            EmptyView()
        }
    }
}

extension NSWindow {
    /// The app has exactly one real window; everything else AppKit creates
    /// under us is a panel and should not drive capture decisions.
    var isMirrorWindow: Bool { !(self is NSPanel) }
}

/// Simple centered card used for every non-streaming state.
struct OverlayCard<Content: View>: View {
    let systemImage: String?
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 12) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
            }
            Text(title).font(.headline)
            content
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: 380)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Hosts the Metal view and repaints only when a frame actually arrives.
struct MetalMirrorView: NSViewRepresentable {
    let session: MirrorSession
    let rotationSteps: Int

    func makeCoordinator() -> MirrorRenderer? {
        MirrorRenderer(store: session.store)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        guard let renderer = context.coordinator else { return view }

        view.device = renderer.metalDevice
        view.delegate = renderer
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(1, 1, 1, 1)
        // Draw on demand rather than at 60 Hz: the tablet sends at most ~16
        // frames a second, and often none at all.
        view.isPaused = true
        view.enableSetNeedsDisplay = true

        session.onFrame = { [weak view] in
            view?.needsDisplay = true
        }
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator?.rotationSteps = rotationSteps
        view.needsDisplay = true
    }
}
