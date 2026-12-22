import Foundation
import Network

/// Watches for anything changing about the Mac's network interfaces, which is
/// as close as we can get to "the USB cable was just plugged in".
///
/// The tablet presents itself as a USB ethernet gadget, so plugging it in adds
/// an interface — but one with no route to anywhere, so the system's idea of
/// connectivity does not change and there is no single well-defined event that
/// means "reMarkable appeared". Rather than trying to identify the tablet's
/// interface exactly, this treats *any* path update from either monitor as a
/// hint worth re-checking: the check costs one short-lived TCP connect, so a
/// spurious wake is free.
///
/// This is only ever an optimisation. `MirrorSession` polls on its own as well,
/// so a plug-in that produces no path update at all is still picked up, just a
/// couple of seconds later.
///
/// Unchecked because the only mutable state, `lastPoke`, is touched solely from
/// the serial `queue` that the path handlers run on.
final class LinkMonitor: @unchecked Sendable {
    private let monitors: [NWPathMonitor]
    private let queue = DispatchQueue(label: "rm.link-monitor")
    private var lastPoke = Date.distantPast

    init(onChange: @escaping @Sendable @MainActor () -> Void) {
        monitors = [NWPathMonitor(), NWPathMonitor(requiredInterfaceType: .wiredEthernet)]
        for monitor in monitors {
            monitor.pathUpdateHandler = { [weak self] _ in
                guard let self, self.shouldPoke() else { return }
                Task { @MainActor in onChange() }
            }
            monitor.start(queue: queue)
        }
    }

    deinit {
        for monitor in monitors { monitor.cancel() }
    }

    /// An interface coming up produces a burst of updates — several per monitor
    /// — and each one would otherwise kick off its own connection attempt.
    private func shouldPoke() -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = Date()
        guard now.timeIntervalSince(lastPoke) > 0.5 else { return false }
        lastPoke = now
        return true
    }
}
