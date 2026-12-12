import Foundation

/// Whether the person is moving the Workspaces list too fast to read it. The list says so as it
/// scrolls (`movedFast`). An experiment behind `devswitch.workspaces.fastScrollHold`, off by
/// default: with it on, a change of the list's structure that would land in the middle of a fast
/// scroll (a workspace the Mac opened, closed or moved, a row into or out of Needs You) waits for
/// the list to slow, at most `longestHold`, while the rows themselves (a title, an agent's state)
/// keep changing in place.
///
/// Why it is off: on the stress bench (2026-12-05, 10,000 workspaces, a hard scroll, the same
/// simulator host) holding did not save frames (81 ms a second late against 86 without it, within
/// the runs' noise) and the changes that had waited then landed together, which moved the row
/// being read (5 shifts of up to 89 pt against none). At a few hundred workspaces it changed
/// nothing measurable. The switch stays so the two can be compared on a phone.
@MainActor
public final class ListMotion {
    /// Points a second from which the rows count as unreadable: about two screens of rows.
    public static let fastSpeed: Double = 1_500
    /// How long after its last fast step the list still counts as fast (a coast's steps come a
    /// frame apart, 8 to 17 ms).
    public static let linger: TimeInterval = 0.12
    /// The longest a change waits for a fast list.
    public static let longestHold: TimeInterval = 3
    /// `devswitch.workspaces.fastScrollHold`: `off` (the default: every change at once), `on`, or
    /// `list` (only the list's own applies wait, the Mac's trees do not).
    public static let switchName = "workspaces.fastScrollHold"

    private var fastUntil: TimeInterval = -.infinity

    public init() {}

    /// The list moved a step at `fastSpeed` or more.
    public func movedFast(now: TimeInterval) {
        fastUntil = now + Self.linger
    }

    /// Whether structure changes wait now.
    public func isFast(now: TimeInterval) -> Bool {
        now < fastUntil && Self.isOn
    }

    /// Whether the list has moved fast since `time` (a change that waited through it waited by
    /// design: the bench does not time it).
    public func wasFast(since time: TimeInterval) -> Bool {
        fastUntil >= time && Self.isOn
    }

    /// Whether the Mac's whole trees wait too (`WorkspaceSync.movesFast`): not with the switch on
    /// `list`, which holds only the list's own applies.
    public func holdsTrees(now: TimeInterval) -> Bool {
        isFast(now: now) && Self.choice == "on"
    }

    public static var isOn: Bool {
        let choice = Self.choice
        return choice == "on" || choice == "list"
    }

    private static var choice: String? {
        UserDefaults.standard.string(forKey: DevSwitches.keyPrefix + switchName)
    }
}
