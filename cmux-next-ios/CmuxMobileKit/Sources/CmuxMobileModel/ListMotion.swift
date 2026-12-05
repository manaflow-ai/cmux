import Foundation

/// Whether the person is moving the Workspaces list too fast to read it. The list says so as it
/// scrolls (`movedFast`); a change of the list's structure that would land in the middle of that
/// (a workspace the Mac opened, closed or moved, a row into or out of Needs You) waits for the
/// list to slow, at most `longestHold`. Rows cannot be read at that speed, and each such change
/// rebuilt the list's sections and applied a whole snapshot in the frame it landed in: one frame
/// dropped a change at a few hundred workspaces, two or three at 10,000 (2026-12-05). The rows
/// themselves (a title, an agent's state) keep changing in place while the structure waits.
@MainActor
public final class ListMotion {
    /// Points a second from which the rows count as unreadable: about two screens of rows.
    public static let fastSpeed: Double = 1_500
    /// How long after its last fast step the list still counts as fast (a coast's steps come a
    /// frame apart, 8 to 17 ms).
    public static let linger: TimeInterval = 0.12
    /// The longest a change waits for a fast list.
    public static let longestHold: TimeInterval = 3
    /// `devswitch.workspaces.fastScrollHold`: `on` (the default), `list` (only the list's own
    /// applies wait, the Mac's trees do not) or `off` (every change at once).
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

    /// Whether the Mac's whole trees wait too (`WorkspaceSync.movesFast`): not with the switch on
    /// `list`, which holds only the list's own applies.
    public func holdsTrees(now: TimeInterval) -> Bool {
        isFast(now: now) && UserDefaults.standard.string(forKey: DevSwitches.keyPrefix + Self.switchName) != "list"
    }

    public static var isOn: Bool {
        UserDefaults.standard.string(forKey: DevSwitches.keyPrefix + switchName) != "off"
    }
}
