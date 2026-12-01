import AppKit
import CmuxNextCompat
import CmuxNextFocusUI
import CmuxNextWakeups

/// A retained AppKit application reference that can safely cross the resolver
/// queue. Reading `NSRunningApplication.processIdentifier` can make a
/// synchronous LaunchServices request, so the resolver keeps that lookup off
/// the main actor.
nonisolated final class NoActivateApplicationReference: @unchecked Sendable { // crash-allow: immutable AppKit reference is only read by the resolver queue and main handoff.
    let application: NSRunningApplication

    init(_ application: NSRunningApplication) {
        self.application = application
    }
}

/// The AppKit host: global input state and cooperative activation.
@MainActor
final class AppKitKeyboardGuardHost: NoActivateKeyboardGuard.Host {
    /// True once the guard stopped (an update relaunch's startup ended): a hand-back still queued
    /// then does nothing, so it never undoes the click that ended it.
    var stopped: () -> Bool = { false }
    var mouseButtonDown: Bool { SyntheticInput.hardwareButtons != 0 }
    var commandHeld: Bool { NSEvent.modifierFlags.contains(.command) }
    var isAppActive: Bool { NSApp.isActive }
    var now: ContinuousClock.Instant { .now }
    private let intentWait = DemandTimer(owner: "NoActivateKeyboardGuard.intentArrival")

    func schedule(after delay: Duration, _ body: @escaping @MainActor @Sendable () -> Void) {
        intentWait.schedule(after: delay) { @MainActor in body() }
    }

    func giveActivationBack(to app: NSRunningApplication?) {
        // Deactivate synchronously so the guard never retains the keyboard. The handoff is deferred: off the main actor a
        // previous app with no window on screen gives way to one that has one (NoActivateGiveBackTarget), then it activates.
        NSApp.deactivate()
        NoActivateGiveBackTarget.resolve(app) { target in
            MainDelivery().run { [weak self] in
                guard self?.stopped() != true, !target.isTerminated else { return }
                NSApp.yieldActivation(to: target)
                _ = target.activate(from: .current, options: [])
            }
        }
    }
}
