import SwiftUI

/// Pairs the tablet for Wi-Fi when asked to, and puts the questions that come
/// up. Shared by the toolbar button and Settings, each showing its own alerts
/// so that they appear on the window you are looking at.
struct WiFiPairing: ViewModifier {
    let session: MirrorSession
    @Binding var isRequested: Bool
    var onPaired: () -> Void = {}

    @State private var asksAboutSSH = false
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .onChange(of: isRequested) { _, requested in
                guard requested else { return }
                isRequested = false
                if DeviceConnection.hasUSBLink() {
                    pair(turningOnSSH: false)
                } else {
                    failure = "Connect the tablet with the USB cable first. "
                        + "It only has to be done once."
                }
            }
            .alert("Let the tablet accept SSH over Wi-Fi?", isPresented: $asksAboutSSH) {
                Button("Turn On") { pair(turningOnSSH: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    """
                    The mirror needs it to work without the cable. Anyone on the same \
                    network can then try to log in to the tablet, but needs your key or \
                    its root password. It stays on until you turn it off in Settings.
                    """)
            }
            .alert(
                "Couldn't pair for Wi-Fi",
                isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {
                Button("OK") {}
            } message: {
                Text(failure ?? "")
            }
    }

    private func pair(turningOnSSH: Bool) {
        Task {
            do {
                if try await session.pair(turningOnSSH: turningOnSSH) {
                    onPaired()
                } else {
                    asksAboutSSH = true
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

extension View {
    func pairsForWiFi(
        _ session: MirrorSession, when isRequested: Binding<Bool>,
        onPaired: @escaping () -> Void = {}
    ) -> some View {
        modifier(WiFiPairing(session: session, isRequested: isRequested, onPaired: onPaired))
    }
}
