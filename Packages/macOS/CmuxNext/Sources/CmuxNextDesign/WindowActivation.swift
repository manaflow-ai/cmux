public import AppKit

/// The app's NSApplication when it can refuse activation: while it does (an update relaunch's
/// startup, `UpdateRelaunchFocus`), windows that open or come forward are ordered in without taking
/// key, so the app the user is in keeps the keyboard.
@MainActor public protocol ActivationRefusing: AnyObject {
    var refusesActivation: Bool { get set }
    /// One-shot launch flag for a foreground update relaunch (`UpdateRelaunchFront`): while true,
    /// presenting the front window activates the app (ignoring other apps) and focuses it to front.
    var relaunchToFront: Bool { get set }
}

/// The one owner of window ordering, key-window changes and app activation.
/// Under `CMUX_NEXT_NO_ACTIVATE=1` (``WindowPlacement/noActivate``) no path
/// makes a window key or activates the app: a relaunch must never take the
/// focus from the user's current app. Every call site that shows, raises or
/// focuses a window, or activates the app, goes through here.
@MainActor
public struct WindowActivation {
    public init() {}
    /// Why a window is ordered in.
    public nonisolated enum Intent: Sendable, Equatable {
        /// A window appears (launch, restore, new window).
        case present
        /// A window appears that this client's user did not ask to see
        /// (automation, Option on a tear-off): behind the others, never key.
        case presentBehind
        /// Brings a window forward inside the app (key, no app activation).
        case raise
        /// The user or a CLI verb brings a window forward, focuses it and
        /// activates the app.
        case focus
        /// Brings a window forward without making it key or activating the
        /// app: a link opened in the background (Cmd held) or by a script.
        case bringForward
        /// Reopens the app from the Dock or another launcher. Ordering the
        /// window front without making it key avoids CEF's synchronous
        /// make-key restore path, which can wait on WindowServer during the
        /// Dock animation. Activation then gives the window focus normally.
        case reopen
    }

    /// How a window is ordered in, and whether the app activates.
    public nonisolated struct Plan: Sendable, Equatable {
        public enum Order: Sendable, Equatable {
            case makeKeyAndOrderFront
            case orderFrontRegardless
            /// In front of the app's other windows, without the keys.
            case orderFront
            case orderBack
        }

        public var order: Order
        public var activatesApp: Bool
    }

    /// The pure rule. Bring-forward orders a window front without the keys
    /// in every launch. No-activate never makes a window key and never
    /// activates: a presented window goes behind the others (or in front
    /// on an agent's test screen), a focused one is ordered front without
    /// the keys.
    /// `startsBehind` (an update relaunch's startup): a window that appears or is raised goes in
    /// front of the app's windows without the keys; a user's focus keeps its plan.
    /// `relaunchToFront` (a foreground update relaunch): presenting or raising the front window
    /// also activates the app so it comes back in front of whatever took focus while the previous
    /// process exited.
    public nonisolated static func plan(_ intent: Intent, noActivate: Bool, testScreen: Bool,
                                        startsBehind: Bool = false, relaunchToFront: Bool = false) -> Plan {
        // In front of the app's windows, never key, in any launch.
        if intent == .bringForward { return Plan(order: .orderFront, activatesApp: false) }
        // Dock reopen callbacks run synchronously on AppKit's event path. CEF
        // swizzles makeKeyAndOrderFront and may block in WindowServer while the
        // Dock restore animation is active, which prevents the app from
        // dispatching the next click. Order first, then activate without the
        // synchronous make-key call.
        if intent == .reopen {
            return noActivate
                ? Plan(order: .orderFrontRegardless, activatesApp: false)
                : Plan(order: .orderFront, activatesApp: true)
        }
        if startsBehind, !noActivate, intent == .present || intent == .raise { return Plan(order: .orderFront, activatesApp: false) }
        if intent == .presentBehind {
            return Plan(order: noActivate && testScreen ? .orderFrontRegardless : .orderBack, activatesApp: false)
        }
        guard noActivate else {
            let activates = intent == .focus || (relaunchToFront && !startsBehind && (intent == .present || intent == .raise))
            return Plan(order: .makeKeyAndOrderFront, activatesApp: activates)
        }
        switch intent {
        case .present, .presentBehind: return Plan(order: testScreen ? .orderFrontRegardless : .orderBack, activatesApp: false)
        case .raise, .focus, .bringForward, .reopen: return Plan(order: .orderFrontRegardless, activatesApp: false)
        }
    }

    /// One-shot launch flag for a foreground update relaunch (`UpdateRelaunchFront`), stored on
    /// the app instance (`ActivationRefusing`) rather than global mutable state.
    public static var relaunchToFront: Bool {
        get { (NSApp as? any ActivationRefusing)?.relaunchToFront == true }
        set { (NSApp as? any ActivationRefusing)?.relaunchToFront = newValue }
    }

    /// Completes a foreground update relaunch once the front window is visible (unless stage 0 is
    /// still waiting to swap, in which case `LaunchShell.swap` finishes it), then clears the flag.
    public static func finishRelaunchToFront(window: NSWindow?, ordersWindowsIn: Bool, noActivate: Bool, stageZeroActive: Bool) {
        guard relaunchToFront, !stageZeroActive else { return }
        if ordersWindowsIn, !noActivate, let window, window.isVisible { show(window, .focus) }
        relaunchToFront = false
    }

    /// Told after ``show(_:_:)`` ordered `window` in: true in front of the app's windows, false
    /// behind them. The app's one record of its window order (the window registry's recency,
    /// saved as each window's restore order) follows it, together with key-window changes, so no
    /// path asks the window server for the order (cx-8w027.25).
    public static var didOrder: ((NSWindow, _ inFront: Bool) -> Void)?

    /// Orders `window` in for `intent` by the rule.
    public static func show(_ window: NSWindow, _ intent: Intent) {
        let startsBehind = (NSApp as? any ActivationRefusing)?.refusesActivation == true
        let forceFront = relaunchToFront && !startsBehind
        let plan = plan(intent, noActivate: WindowPlacement.noActivate, testScreen: WindowPlacement.testScreen != nil,
                        startsBehind: startsBehind, relaunchToFront: forceFront)
        if window.isMiniaturized, intent != .present { window.deminiaturize(nil) }
        switch plan.order {
        case .makeKeyAndOrderFront: window.makeKeyAndOrderFront(nil)
        case .orderFrontRegardless: window.orderFrontRegardless()
        case .orderFront: window.orderFront(nil)
        case .orderBack: window.orderBack(nil)
        }
        didOrder?(window, plan.order != .orderBack)
        if plan.activatesApp { activateApp(ignoringOtherApps: forceFront) }
    }

    /// Orders `window` in at its place in `order` (front first; nil for a window not made yet),
    /// a restored window stack: below the nearest shown window in front of it, else above the
    /// nearest shown one behind it. Never key, never activates; the caller's order record
    /// already places it there. False (nothing ordered) when no other window of `order` shows.
    public static func restack(_ window: NSWindow, in order: [NSWindow?]) -> Bool {
        guard let index = order.firstIndex(where: { $0 === window }) else { return false }
        // A full-screen window is on its own Space: ordering against it could move the window there.
        let shown = { (other: NSWindow?) in other.flatMap { $0.isVisible && !$0.styleMask.contains(.fullScreen) ? $0 : nil } }
        if let front = order[..<index].reversed().lazy.compactMap(shown).first {
            window.order(.below, relativeTo: front.windowNumber)
        } else if let back = order[(index + 1)...].lazy.compactMap(shown).first {
            window.order(.above, relativeTo: back.windowNumber)
        } else {
            return false
        }
        return true
    }

    /// Activates the app, unless launched with no-activate or activation refusal.
    /// `ignoringOtherApps` is used only for explicit foreground update relaunches, where the
    /// previous process exited so another app became frontmost while the installer swapped bundles.
    public static func activateApp(ignoringOtherApps: Bool = false) {
        guard !WindowPlacement.noActivate, (NSApp as? any ActivationRefusing)?.refusesActivation != true else { return }
        if ignoringOtherApps {
            // focus-route: foreground update relaunch brings the updated app back in front
            NSApp.activate(ignoringOtherApps: true)
        } else {
            NSApp.activate()
        }
    }
}
