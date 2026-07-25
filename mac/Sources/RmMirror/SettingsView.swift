import SwiftUI

/// The Settings window, reachable from the app menu or with ⌘,.
///
/// One decision matters here, so there is one control: how hard the tablet
/// should work to keep the mirror current.
struct SettingsView: View {
    @Bindable var session: MirrorSession

    /// The slider drives position rather than fps directly, so the log mapping
    /// stays in one place and dragging feels even across the whole range.
    private var position: Binding<Double> {
        Binding(
            get: { CaptureRate.position(for: session.maxFPS) },
            set: { session.maxFPS = CaptureRate.fps(at: $0) })
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Slider(value: position, in: 0...1) {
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
