import AppKit
import SwiftUI

/// What the user picks in Settings.
///
/// A theme is only ever how the window draws the page. The decoded pixels, and
/// so anything copied to the pasteboard, stay as the tablet sent them: a
/// screenshot is usually headed for a document with white pages.
enum Theme: String, CaseIterable, Identifiable {
    /// Light or dark, whichever the Mac is in.
    case automatic = "default"
    case light
    case dark
    case christmas

    static let key = "theme"

    var id: Self { self }

    var name: String {
        switch self {
        case .automatic: "Default"
        case .light: "Light"
        case .dark: "Dark"
        case .christmas: "Christmas"
        }
    }

    /// What the app's own chrome is forced to, so the toolbar never disagrees
    /// with the page under it. Nil leaves it to the Mac.
    var appearance: NSAppearance? {
        switch self {
        case .automatic: nil
        case .light: NSAppearance(named: .aqua)
        case .dark, .christmas: NSAppearance(named: .darkAqua)
        }
    }

    func look(in colorScheme: ColorScheme) -> PageLook {
        switch self {
        case .automatic: colorScheme == .dark ? .dark : .light
        case .light: .light
        case .dark: .dark
        case .christmas: .christmas
        }
    }
}

/// A theme with "whatever the Mac is doing" already settled: what the renderer
/// draws.
enum PageLook {
    case light, dark, christmas
}
