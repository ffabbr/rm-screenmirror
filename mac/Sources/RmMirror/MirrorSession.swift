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

    private(set) var state: State = .idle
    private(set) var stats = StreamStats()
    private(set) var info: StreamInfo?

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

    static let captureRateKey = "captureRateFPS"

    init() {
        let stored = UserDefaults.standard.double(forKey: Self.captureRateKey)
        maxFPS = stored > 0 ? stored : CaptureRate.maximum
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

    private let device = DeviceConnection()
    private var agent: DeviceConnection.AgentProcess?
    private var client: StreamClient?
    private var retryTask: Task<Void, Never>?
    private var stopped = true

    var onFrame: (() -> Void)?

    func start() {
        // Re-activating the app fires onAppear again; without this guard a
        // second session would start a second agent, and each would kill the
        // other's process on launch.
        guard stopped else { return }
        stopped = false
        connect()
    }

    func stop() {
        stopped = true
        retryTask?.cancel()
        retryTask = nil
        client?.disconnect()
        client = nil
        agent?.terminate()
        agent = nil
        state = .idle
    }

    func restart() {
        guard !stopped else { return }
        client?.disconnect()
        client = nil
        agent?.terminate()
        agent = nil
        connect()
    }

    private func connect() {
        guard !stopped else { return }
        retryTask?.cancel()
        state = .connecting("Looking for reMarkable…")

        retryTask = Task { [weak self] in
            guard let self else { return }

            // Waiting for the cable is the normal case, not an error.
            while !Task.isCancelled {
                if await Task.detached(priority: .userInitiated, operation: {
                    DeviceConnection.isDeviceReachable()
                }).value {
                    break
                }
                self.state = .waitingForDevice
                try? await Task.sleep(for: .seconds(2))
            }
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
                FileHandle.standardError.write(Data("[agent-start] \(error)\n".utf8))
                self.state = .failed(error.localizedDescription)
                return
            }

            self.state = .connecting("Connecting to stream…")
            // Give the agent a moment to bind its port before dialling it.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self.openStream()
        }
    }

    private func openStream() {
        let client = StreamClient(store: store)
        self.client = client

        client.onReady = { [weak self] info in
            Task { @MainActor in
                guard let self else { return }
                self.info = info
                self.state = .streaming
                // Re-assert both settings: the window may have been hidden, or
                // the rate changed, while we were reconnecting.
                client.setWatching(self.isWindowVisible)
                client.setCaptureRate(fps: self.maxFPS)
            }
        }
        client.onFrame = { [weak self] in
            Task { @MainActor in self?.onFrame?() }
        }
        client.onStats = { [weak self] stats in
            Task { @MainActor in self?.stats = stats }
        }
        client.onError = { [weak self] error in
            FileHandle.standardError.write(Data("[stream] \(error)\n".utf8))
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                // A dropped stream usually just means the cable came out.
                // Fall back to waiting rather than showing a hard failure.
                self.client?.disconnect()
                self.client = nil
                self.agent?.terminate()
                self.agent = nil
                self.info = nil
                self.connect()
            }
        }
        client.connect()
    }
}
