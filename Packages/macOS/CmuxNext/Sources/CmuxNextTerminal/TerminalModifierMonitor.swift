import AppKit
import CmuxNextWakeups

@MainActor private final class ModifierMonitorBox {
    var token: Any?
    func remove() {
        guard let token else { return }
        NSEvent.removeMonitor(token)
        self.token = nil
    }
}

/// Seam adapter (PATTERNS.md P2): AppKit's local event monitor for modifier changes, delivered
/// to a main-actor handler. A terminal installs one while the pointer is over it, so Command
/// pressed or released there reaches it even without focus (a key event goes only to the
/// focused view), and removes it when the pointer leaves or the view is hidden, parked or leaves its
/// window. Its handler holds the terminal weakly.
@MainActor final class TerminalModifierMonitor {
    private let box = ModifierMonitorBox()
    private let changed: @MainActor (NSEvent.ModifierFlags) -> Void

    init(_ changed: @escaping @MainActor (NSEvent.ModifierFlags) -> Void) {
        self.changed = changed
    }

    // cx-t7hu: nonisolated deinit so off-main release still removes the NSEvent monitor on MainActor.
    nonisolated deinit {
        let box = box
        MainDelivery().run { box.remove() }
    }

    var isInstalled: Bool { box.token != nil }

    func install() {
        guard box.token == nil else { return }
        box.token = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [changed] event in
            // main-proof: AppKit runs local event monitors on the main thread, in sendEvent
            MainActor.assumeIsolated { changed(event.modifierFlags) }
            return event
        }
    }

    func remove() {
        box.remove()
    }
}
