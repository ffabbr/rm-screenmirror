import Carbon.HIToolbox
import Foundation

/// A keyboard shortcut that works whatever app is in front.
///
/// Carbon's hot-key API rather than `NSEvent.addGlobalMonitorForEvents`: a
/// global monitor needs Accessibility permission — a trip to System Settings
/// before the app works at all — and, being only a monitor, cannot stop the
/// keystroke also reaching whatever the user is actually typing into.
/// `RegisterEventHotKey` needs no permission and takes the combination
/// exclusively, which is what "shortcut" means everywhere else on the system.
///
/// Carbon is ancient and this corner of it is not deprecated; every Swift
/// package that offers global shortcuts is a wrapper around these same four
/// calls, and the app deliberately carries no third-party code.
@MainActor
final class GlobalHotKey {
    // Carbon's opaque handles, which Swift cannot know are safe to touch from
    // the nonisolated deinit. They are written once during init and read only
    // to tear the registration down, both on the main actor.
    private nonisolated(unsafe) var hotKey: EventHotKeyRef?
    private nonisolated(unsafe) var handler: EventHandlerRef?
    private let action: () -> Void

    /// Identifies our hot key in the callback. Four-character codes are how
    /// Carbon has always done this; the value is arbitrary and private to us.
    private static let signature = OSType(0x524D_4D52)  // 'RMMR'

    /// Registers the shortcut, or returns nil if the system will not give it to
    /// us — most likely because something else already owns the combination.
    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.action = action

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyPressed))

        // Passed unretained: this object owns the registration and tears it
        // down in deinit, so the callback cannot outlive it.
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard
            InstallEventHandler(
                GetApplicationEventTarget(), hotKeyEventHandler, 1, &eventType, context,
                &handler) == noErr
        else { return nil }

        let id = EventHotKeyID(signature: Self.signature, id: 1)
        guard
            RegisterEventHotKey(
                keyCode, modifiers, id, GetApplicationEventTarget(), 0, &hotKey) == noErr,
            hotKey != nil
        else {
            if let handler { RemoveEventHandler(handler) }
            handler = nil
            return nil
        }
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }

    fileprivate func fire() { action() }

    /// Carbon's key and modifier codes, named here so that Carbon stays inside
    /// this one file.
    static let keyC = UInt32(kVK_ANSI_C)
    /// ⇧⌃⌥⌘ together — the "hyper" combination, deep enough that nothing else
    /// on the system claims it.
    static let hyper = UInt32(shiftKey | controlKey | optionKey | cmdKey)
}

/// Carbon calls this from the main event loop, which is why stepping onto the
/// main actor is an assertion rather than a hop: a hop would put the copy a
/// run-loop turn later than the keystroke for no reason.
private func hotKeyEventHandler(
    _ callRef: EventHandlerCallRef?, _ event: EventRef?, _ context: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let context else { return OSStatus(eventNotHandledErr) }
    // Resolved out here rather than inside the closure: the pointer is not
    // Sendable and Swift will not let it cross, where the object it names is a
    // main-actor class and therefore is.
    let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(context).takeUnretainedValue()
    MainActor.assumeIsolated { hotKey.fire() }
    return noErr
}
