import AppKit
import SwiftUI

@main
struct RmMirrorApp: App {
    @State private var session = MirrorSession()

    var body: some Scene {
        // Not just "reMarkable": the official desktop app uses that, and two
        // identically titled windows are needlessly confusing.
        Window("reMarkable Mirror", id: MirrorWindow.id) {
            MirrorWindow(session: session)
                // Roughly the tablet's own 3:4, small enough to tuck beside
                // something else but still large enough to read handwriting.
                .frame(minWidth: 460, minHeight: 620)
                .onAppear { session.start() }
        }
        // The tablet's shape, and just wide enough for the whole toolbar.
        .defaultSize(width: 570, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {}

            // ⌃⌘F is the system binding and stays; this is a second one that
            // does not need the window to give up the Command key.
            CommandGroup(after: .windowArrangement) {
                Button("Toggle Full Screen") {
                    NSApplication.shared.mirrorWindow?.toggleFullScreen(nil)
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
