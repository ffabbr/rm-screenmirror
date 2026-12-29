import SwiftUI

/// Whether the mirror window's toolbar carries a copy of the rate slider.
/// Shared between the toolbar and the Settings toggle that controls it.
enum ToolbarRatePreference {
    static let key = "showsRateSliderInToolbar"
}

/// Whether ink is played back as it was written, shared between Settings and
/// the mirror window.
enum SmoothStrokesPreference {
    static let key = "smoothsStrokes"
}

/// The Settings window, reachable from the app menu or with ⌘,.
///
/// The rate lives here in full — with what it costs the tablet spelled out —
/// whether or not the toolbar is also showing it.
struct SettingsView: View {
    @Bindable var session: MirrorSession
    @AppStorage(ToolbarRatePreference.key) private var showsInToolbar = true
    @AppStorage(SmoothStrokesPreference.key) private var smoothsStrokes = false
    @AppStorage(Theme.key) private var theme = Theme.automatic
    @State private var wantsPairing = false
    @State private var asksToUnpair = false
    @State private var unpairFailure: String?

    var body: some View {
        Form {
            Section {
                Picker("Theme", selection: $theme) {
                    ForEach(Theme.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            } header: {
                Text("Theme")
            } footer: {
                explanation(
                    """
                    Default follows your Mac's light or dark mode. Themes only \
                    change this window: the tablet, and anything you copy, stay \
                    as they are.
                    """)
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Slider(value: $session.captureStep, in: CaptureRate.stepRange, step: 1) {
                        Text("Update rate")
                    } minimumValueLabel: {
                        Label("Efficient", systemImage: "leaf")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Label("Smooth", systemImage: "hare")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text(CaptureRate.describe(fps: session.maxFPS))
                            .font(.callout)
                        Spacer()
                        Text(loadDescription)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(loadColor)
                    }

                    explanation(rateAdvice)
                }
                .padding(.vertical, 4)
            } header: {
                Text("While you're drawing")
            } footer: {
                explanation(
                    """
                    When you stop, the tablet idles regardless of this setting, \
                    and it stops entirely while this window isn't visible.
                    """)
            }

            Section {
                LabeledContent(session.isPaired ? "Paired" : "Not paired") {
                    if session.isPaired {
                        Button("Unpair…") { asksToUnpair = true }
                    } else {
                        Button("Pair…") { wantsPairing = true }
                    }
                }
            } header: {
                Text("Wi-Fi")
            } footer: {
                explanation(unpairFailure ?? wifiAdvice)
            }
            .pairsForWiFi(session, when: $wantsPairing)
            .confirmationDialog("Unpair the tablet?", isPresented: $asksToUnpair) {
                Button("Unpair") { unpair(turningOffSSH: false) }
                // The tablet's own switch can only be reached over the cable.
                if DeviceConnection.hasUSBLink() {
                    Button("Unpair and Turn Off SSH over Wi-Fi") { unpair(turningOffSSH: true) }
                }
            } message: {
                Text(
                    """
                    The tablet goes on accepting SSH over Wi-Fi unless you turn that off \
                    too, which takes the cable. Other tools may rely on it.
                    """)
            }

            Section {
                Toggle("Smooth strokes", isOn: $smoothsStrokes)
            } footer: {
                explanation(
                    """
                    Writes strokes out the way you drew them instead of a piece \
                    at a time, \(smoothingDelay) behind the pen at this update \
                    rate. Costs the tablet nothing.
                    """)
            }

            Section {
                Toggle("Show in the toolbar", isOn: $showsInToolbar)
            } footer: {
                explanation(
                    """
                    Puts the same slider next to the mirror's window controls. \
                    It hides itself when the window is too narrow for it.
                    """)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var wifiAdvice: String {
        session.isPaired
            ? """
            Turn on Wireless in the toolbar to mirror without the cable. It turns \
            itself off after ten minutes hidden or out of reach, and never keeps the \
            tablet awake.
            """
            : "Connect the cable once to pair, then mirror without it on the same network."
    }

    private func unpair(turningOffSSH: Bool) {
        Task {
            do {
                try await session.unpair(turningOffSSH: turningOffSSH)
                unpairFailure = nil
            } catch {
                unpairFailure = error.localizedDescription
            }
        }
    }

    private func explanation(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var smoothingDelay: String {
        let seconds = StrokeSmoother.expectedDelay(fps: session.maxFPS)
        return seconds < 1
            ? String(format: "about %.1f s", seconds) : String(format: "about %.0f s", seconds)
    }

    private var load: Double { CaptureRate.estimatedTabletLoad(fps: session.maxFPS) }

    private var loadDescription: String {
        String(format: "≈%.0f%% of a tablet core", load * 100)
    }

    private var loadColor: Color {
        switch load {
        case ..<0.25: .secondary
        case ..<0.7: .orange
        default: .red
        }
    }

    private var rateAdvice: String {
        switch load {
        case ..<0.15:
            return "Barely touches the tablet. Good for leaving the mirror up all day."
        case ..<0.5:
            return "A comfortable middle: clearly live, with plenty of headroom left."
        default:
            return
                "Smoothest, but the tablet is near its limit and competes with its own "
                + "drawing. Ease off if the pen starts feeling laggy on the tablet itself."
        }
    }
}
