import SwiftUI

/// Whether the mirror window's toolbar carries a copy of the rate slider.
/// Shared between the toolbar and the Settings toggle that controls it.
enum ToolbarRatePreference {
    static let key = "showsRateSliderInToolbar"
}

/// The Settings window, reachable from the app menu or with ⌘,.
///
/// The rate lives here in full — with what it costs the tablet spelled out —
/// whether or not the toolbar is also showing it.
struct SettingsView: View {
    @Bindable var session: MirrorSession
    @AppStorage(ToolbarRatePreference.key) private var showsInToolbar = true

    var body: some View {
        Form {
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

                    Text(explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            } header: {
                Text("While you're drawing")
            } footer: {
                Text(
                    """
                    When you stop, the tablet idles regardless of this setting, \
                    and it stops entirely while this window isn't visible.
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Toggle("Show in the toolbar", isOn: $showsInToolbar)
            } footer: {
                Text(
                    """
                    Puts the same slider next to the mirror's window controls. \
                    It hides itself when the window is too narrow for it.
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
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

    private var explanation: String {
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
