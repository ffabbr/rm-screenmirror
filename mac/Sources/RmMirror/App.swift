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

            // ⌃⌘F is the system binding and stays; this is a second one that
            // does not need the window to give up the Command key.
            CommandGroup(after: .windowArrangement) {
                Button("Toggle Full Screen") {
                    let window = NSApplication.shared.keyWindow
                        ?? NSApplication.shared.windows.first(where: { $0.isMirrorWindow })
                    window?.toggleFullScreen(nil)
                }
                .keyboardShortcut("f", modifiers: [.control, .option])
            }
        }

        // Gives the app-menu "Settings…" item and its ⌘, shortcut for free.
        Settings {
            SettingsView(session: session)
        }
    }
}

struct MirrorWindow: View {
    @Bindable var session: MirrorSession
    /// Turns the user has asked for on top of whatever the tablet reports.
    /// Keeping the two apart is what lets the button win: auto-rotation moves
    /// the baseline, and the user's correction rides along with it instead of
    /// being wiped out by the next rotation.
    @State private var manualTurns = 0
    @State private var alwaysOnTop = false
    @AppStorage(ToolbarRatePreference.key) private var wantsRateSlider = true
    @AppStorage("showsPenPointer") private var showsPointer = true
    @AppStorage(SmoothStrokesPreference.key) private var smoothsStrokes = false
    @AppStorage(Theme.key) private var theme = Theme.automatic
    @Environment(\.colorScheme) private var colorScheme
    @State private var isWideEnoughForRateSlider = true
    @State private var optionIsDown = false
    @State private var modifierMonitor: Any?
    @State private var keyMonitor: Any?
    @State private var globalHotKey: GlobalHotKey?
    /// Drives the brief "Copied" confirmation, which is the only sign a
    /// keystroke that puts something on the pasteboard did anything at all.
    @State private var showCopied = false
    @State private var copiedFlashTask: Task<Void, Never>?

    /// Window width below which the rate slider is dropped from the toolbar.
    /// Measured: at 480pt the title, slider and buttons no longer fit and
    /// AppKit collapses the lot behind an overflow chevron, which is worse
    /// than not offering the slider at all. That was with two buttons; the
    /// pointer toggle adds one more button's width.
    private static let rateSliderMinimumWidth: CGFloat = 540

    /// What the mirror is actually drawn at: the tablet's own orientation,
    /// plus the user's turns.
    private var rotationSteps: Int {
        (session.orientation.rotationSteps + manualTurns) & 3
    }

    var body: some View {
        MetalMirrorView(
            session: session, rotationSteps: rotationSteps, showsPointer: showsPointer,
            look: theme.look(in: colorScheme),
            smoothsStrokes: smoothsStrokes, captureFPS: session.maxFPS)
            // On the app rather than the window, so Settings matches too. Not
            // `preferredColorScheme`, which on macOS does not reliably let go
            // again when it goes back to nil.
            .onChange(of: theme, initial: true) { _, theme in
                NSApplication.shared.appearance = theme.appearance
            }
            .overlay { statusOverlay }
            .overlay(alignment: .bottom) { copiedConfirmation }
            // Minimised, hidden, fully covered, or on another Space: in all of
            // those the tablet should stop working for us. Occlusion state
            // alone misses app-level hiding, so watch each route explicitly.
            .onReceive(visibilityEvents) { _ in
                session.isWindowVisible = Self.mirrorWindowIsVisible()
            }
            // Track Option so the rotate button can show which way it will go.
            // A local monitor only sees events while this app is active, so
            // releasing Option in another app never reaches us — hence also
            // clearing the flag whenever we stop being frontmost.
            .onAppear {
                modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
                    event in
                    optionIsDown = event.modifierFlags.contains(.option)
                    return event
                }
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard isCopyKey(event) else { return event }
                    copyScreen()
                    // Swallowed, so an unhandled keystroke doesn't beep.
                    return nil
                }
                // The same thing from anywhere, for a hand that is in another
                // app. Four modifiers because a combination this deep is one
                // nothing else claims — and it is what a single "hyper" key
                // sends.
                globalHotKey = GlobalHotKey(
                    keyCode: GlobalHotKey.keyC, modifiers: GlobalHotKey.hyper
                ) { copyScreen() }
            }
            .onDisappear {
                if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
                modifierMonitor = nil
                if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
                keyMonitor = nil
                // Deregisters the shortcut, handing the combination back to
                // whoever wants it next.
                globalHotKey = nil
                copiedFlashTask?.cancel()
            }
            .onReceive(NotificationCenter.default.publisher(
                for: NSApplication.didResignActiveNotification)
            ) { _ in
                optionIsDown = false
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
                    // Hidden here only: the agent keeps forwarding the pen,
                    // which costs it no captures, so switching back on shows
                    // the dot at once rather than at the next movement.
                    Toggle(isOn: $showsPointer) {
                        Label("Pointer", systemImage: "laser.burst")
                    }
                    .help(showsPointer ? "Hide the pen pointer" : "Show the pen pointer")

                    // Holding Option flips the button to its opposite, the way
                    // Option does throughout the system. `& 3` on +3 is the
                    // same as -1 without going negative.
                    Button {
                        manualTurns = (manualTurns + (optionIsDown ? 3 : 1)) & 3
                    } label: {
                        Label(
                            optionIsDown ? "Rotate Left" : "Rotate Right",
                            systemImage: optionIsDown ? "rotate.left" : "rotate.right")
                    }
                    .help(
                        optionIsDown
                            ? "Rotate 90° counter-clockwise"
                            : "Rotate 90° clockwise — hold ⌥ to reverse")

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

    /// Whether an event is the "copy the screen" keystroke.
    ///
    /// Plain C, because with nothing here to type into there is no reason to
    /// make the user reach for a modifier — and ⌘C too, since that is what a
    /// hand reaches for anyway. Anything else held down is somebody else's
    /// shortcut and is passed straight through.
    private func isCopyKey(_ event: NSEvent) -> Bool {
        guard event.window?.isMirrorWindow == true else { return false }
        guard event.charactersIgnoringModifiers?.lowercased() == "c" else { return false }
        return event.modifierFlags.isDisjoint(with: [.option, .control, .shift])
    }

    /// Puts the mirrored screen on the pasteboard, turned the way the window is
    /// showing it — a screenshot should match what you were looking at.
    private func copyScreen() {
        Task {
            // No-op unless the mirror is hidden, in which case the tablet has
            // stopped capturing and the last frame may be stale.
            await session.refreshWhilePaused()
            copyCurrentFrame()
        }
    }

    private func copyCurrentFrame() {
        guard let image = session.store.snapshot(),
            let rotated = Screenshot.rotatedClockwise(image, steps: rotationSteps),
            Screenshot.copyToPasteboard(rotated)
        else {
            // Nothing to copy yet: the stream hasn't produced a frame.
            NSSound.beep()
            return
        }

        copiedFlashTask?.cancel()
        withAnimation(.easeOut(duration: 0.12)) { showCopied = true }
        copiedFlashTask = Task {
            try? await Task.sleep(for: .seconds(0.9))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.25)) { showCopied = false }
        }
    }

    @ViewBuilder
    private var copiedConfirmation: some View {
        if showCopied {
            Text("Copied")
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 28)
                .transition(.opacity)
                // Purely a readout; it must never take the click that was
                // meant for the mirror underneath it.
                .allowsHitTesting(false)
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
                // The session retries on its own now, so the button is a way to
                // skip the wait rather than the only way out.
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Retrying…")
                }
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

        view.device = renderer.metalDevice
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
        context.coordinator?.rotationSteps = rotationSteps
        context.coordinator?.showsPointer = showsPointer
        context.coordinator?.look = look
        context.coordinator?.smoothsStrokes = smoothsStrokes
        context.coordinator?.captureFPS = captureFPS
        view.needsDisplay = true
    }
}
