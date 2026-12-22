import Foundation
import Observation

/// Drives the whole lifecycle: notice the tablet, launch the agent, stream,
/// and recover when the cable comes out.
@MainActor
@Observable
final class MirrorSession {
    enum State: Equatable {
        case idle
        case waitingForDevice
        case connecting(String)
        case streaming
        case failed(String)
    }

    /// How the tablet's own UI is rotated, straight from xochitl.
    ///
    /// The framebuffer is portrait-shaped whichever way the tablet is held —
    /// landscape content is drawn rotated *into* that portrait buffer — so the
    /// mirror has to be told, and cannot work it out from the pixels.
    enum DeviceOrientation: UInt8 {
        case portrait = 0
        case landscape = 1
        case invertedPortrait = 2
        case invertedLandscape = 3

        /// Quarter-turns clockwise needed to put the mirror upright again.
        ///
        /// Measured against the tablet rather than derived from Qt's naming,
        /// which points the other way from what you would guess: with xochitl
        /// reporting `InvertedLandscape`, the mirror reads correctly after one
        /// turn clockwise, and the tablet's landscape toolbar then lands at the
        /// bottom edge where the device puts it.
        var rotationSteps: Int {
            switch self {
            case .portrait: return 0
            case .landscape: return 3
            case .invertedPortrait: return 2
            case .invertedLandscape: return 1
            }
        }
    }

    private(set) var state: State = .idle
    private(set) var orientation: DeviceOrientation = .portrait

    /// How often the tablet captures while you are drawing. Changing this is
    /// sent over the open connection rather than restarting the agent, so the
    /// settings slider stays live as you drag it.
    var maxFPS: Double {
        didSet {
            guard maxFPS != oldValue else { return }
            UserDefaults.standard.set(maxFPS, forKey: Self.captureRateKey)
            client?.setCaptureRate(fps: maxFPS)
        }
    }

    /// `maxFPS` as an index into `CaptureRate.steps`. Both the toolbar and the
    /// settings slider bind to this, so the ladder lives in exactly one place.
    /// It is a `Double` because that is what `Slider` binds to.
    var captureStep: Double {
        get { Double(CaptureRate.step(for: maxFPS)) }
        set { maxFPS = CaptureRate.fps(atStep: Int(newValue.rounded())) }
    }

    private static let captureRateKey = "captureRateFPS"

    init() {
        let stored = UserDefaults.standard.double(forKey: Self.captureRateKey)
        maxFPS = stored > 0 ? stored : CaptureRate.maximum
        linkMonitor = LinkMonitor { [weak self] in self?.linkChanged() }
    }

    /// Whether the mirror window is actually on screen. While it isn't, the
    /// tablet is told to stop capturing.
    var isWindowVisible = true {
        didSet {
            guard isWindowVisible != oldValue else { return }
            client?.setWatching(isWindowVisible)
        }
    }

    let store = FrameStore()

    /// Gets one fresh look at the tablet while capture is paused, and puts the
    /// pause back afterwards.
    ///
    /// A hidden window stops the tablet capturing altogether, which means the
    /// last decoded frame can be minutes old — fine for a window nobody is
    /// looking at, wrong for a screenshot taken from another app. Resuming
    /// makes the agent look immediately, whatever it was waiting for, so this
    /// takes a round trip and a frame's work — about 60 ms of tablet — and not
    /// one period of a rate that may be ten seconds long.
    func refreshWhilePaused() async {
        guard !isWindowVisible, state == .streaming, let client else { return }
        client.setWatching(true)
        try? await Task.sleep(for: .milliseconds(500))
        // Read the flag again rather than assuming: the window may have come
        // back while we were waiting.
        client.setWatching(isWindowVisible)
    }

    private let device = DeviceConnection()
    private var agent: DeviceConnection.AgentProcess?
    private var client: StreamClient?
    private var retryTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var linkMonitor: LinkMonitor?

    /// Consecutive failed attempts, which is what the backoff is computed from.
    /// Reset the moment a stream actually comes up.
    private var failures = 0

    /// 1, 2, 4, then 8 seconds from there on. Long enough not to hammer the
    /// tablet's ssh while it is still booting its USB stack, short enough that
    /// re-seating the cable feels like it just works.
    private var retryDelay: Double { min(8, pow(2, Double(failures - 1))) }

    var onFrame: (() -> Void)?

    func start() {
        // Re-activating the app fires onAppear again; without this guard a
        // second session would start a second agent, and each would kill the
        // other's process on launch.
        guard state == .idle else { return }
        connect()
    }

    /// Starts over at once, without sitting out a backoff the user cannot see.
    func restart() {
        failures = 0
        teardown()
        connect()
    }

    /// Starts over after something went wrong. Counting it keeps a stream that
    /// dies the instant it comes up from spinning the loop at full speed.
    private func reconnectAfterFailure() {
        teardown()
        failures += 1
        connect()
    }

    /// Drops everything belonging to the current attempt, leaving the session
    /// free to start a fresh one.
    private func teardown() {
        retryTask?.cancel()
        retryTask = nil
        watchdog?.cancel()
        watchdog = nil
        client?.disconnect()
        client = nil
        agent?.terminate()
        agent = nil
    }

    /// Something about the machine's network interfaces changed, which usually
    /// means the tablet's cable went in or out. If we are parked — waiting for
    /// the device, or sitting on a failure between retries — take the hint and
    /// try immediately rather than waiting out the timer.
    private func linkChanged() {
        switch state {
        case .idle:
            break  // not started yet
        case .failed, .waitingForDevice:
            restart()
        case .connecting, .streaming:
            // An attempt is already in flight, so normally it should be left to
            // succeed or fail on its own. The cable being gone is the exception
            // — nothing it is waiting on can happen now, and this is what makes
            // an unplug show the right screen at once instead of after the
            // stall watchdog notices.
            if !DeviceConnection.hasUSBLink() { restart() }
        }
    }

    private func connect() {
        retryTask?.cancel()
        // Start from the truth rather than from "looking", so an unplugged Mac
        // never flashes a search it isn't doing.
        state = DeviceConnection.hasUSBLink()
            ? .connecting("Looking for reMarkable…") : .waitingForDevice

        retryTask = Task { [weak self] in
            guard let self else { return }

            // Keep trying until something works or this attempt is replaced.
            // Failures here are nearly always transient — ssh on the tablet
            // isn't up yet, or the previous agent still holds the port — and
            // stopping at the first one used to mean that even unplugging and
            // replugging could not get the app going again.
            while !Task.isCancelled {
                if self.failures > 0 {
                    try? await Task.sleep(for: .seconds(self.retryDelay))
                    guard !Task.isCancelled else { return }
                }

                await self.waitForDevice()
                guard !Task.isCancelled else { return }

                self.state = .connecting("Starting capture agent…")
                let fps = self.maxFPS
                do {
                    let agent = try await Task.detached(priority: .userInitiated) {
                        [device = self.device] in
                        try device.startAgent(maxFPS: fps)
                    }.value
                    guard !Task.isCancelled else {
                        agent.terminate()
                        return
                    }
                    self.agent = agent
                } catch {
                    // Replaced while ssh was still finding out that the cable
                    // had gone; the state is the new attempt's to set now.
                    guard !Task.isCancelled else { return }
                    logLine("agent-start", "\(error)")
                    self.failures += 1
                    // Shown to the user, but not the end of the road: the loop
                    // goes round again after the backoff.
                    self.state = .failed(error.localizedDescription)
                    continue
                }

                self.state = .connecting("Connecting to stream…")
                // Give the agent a moment to bind its port before dialling it.
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                self.openStream()
                return
            }
        }
    }

    /// Blocks until the tablet answers on port 22. Waiting for the cable is the
    /// normal case, not an error.
    ///
    /// No cable and a cable that hasn't finished booting are different
    /// situations, and the window says so: only the first is "connect the
    /// tablet", and there is no point probing the network at all in that case.
    private func waitForDevice() async {
        while !Task.isCancelled {
            guard DeviceConnection.hasUSBLink() else {
                state = .waitingForDevice
                try? await Task.sleep(for: .seconds(1))
                continue
            }

            state = .connecting("Looking for reMarkable…")
            if await Task.detached(priority: .userInitiated, operation: {
                DeviceConnection.isDeviceReachable()
            }).value {
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func openStream() {
        let client = StreamClient(store: store)
        self.client = client

        client.onReady = { [weak self] in
            Task { @MainActor in
                guard let self, self.client === client else { return }
                self.state = .streaming
                // A working stream clears the backoff, so the next hiccup gets
                // retried promptly again.
                self.failures = 0
                self.startWatchdog(for: client)
                // Re-assert both settings: the window may have been hidden, or
                // the rate changed, while we were reconnecting.
                client.setWatching(self.isWindowVisible)
                client.setCaptureRate(fps: self.maxFPS)
            }
        }
        client.onOrientation = { [weak self] code in
            Task { @MainActor in
                guard let self, self.client === client,
                    let orientation = DeviceOrientation(rawValue: code)
                else { return }
                logLine("orientation", "\(orientation)")
                self.orientation = orientation
            }
        }
        // The pointer is drawn by the same renderer as the pixels, so moving
        // it is just another repaint.
        client.onChange = { [weak self] in
            Task { @MainActor in self?.onFrame?() }
        }
        client.onError = { [weak self] error in
            logLine("stream", "\(error)")
            Task { @MainActor in
                // Ignore anything from a client we have already replaced, or it
                // would restart the attempt that succeeded it. A dropped stream
                // usually just means the cable came out, so this falls back to
                // waiting rather than showing a hard failure.
                guard let self, self.client === client else { return }
                self.reconnectAfterFailure()
            }
        }
        client.connect()
    }

    /// Restarts the session if a live stream goes quiet.
    ///
    /// The agent heartbeats every two seconds whatever the capture rate, so a
    /// long silence means the link is wedged rather than idle or merely slow.
    /// A cable pulled mid-stream does not reliably surface as a socket error;
    /// it can just stop delivering. Skipped while the window is hidden, when
    /// nobody is there to see a stall.
    private func startWatchdog(for client: StreamClient) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.client === client else { return }
                guard self.isWindowVisible, self.state == .streaming,
                    client.secondsSinceLastMessage > 8
                else { continue }

                logLine("stream", "no data for 8s, reconnecting")
                self.reconnectAfterFailure()
                return
            }
        }
    }
}
