import Foundation

/// The DEV switch for the Workspaces list's live structure (I40 step P1b, a prototype). Aziz's rules,
/// 2026-12-04: every change the phone receives shows on the next frame, reorders included, also while
/// a finger is down or the list coasts; every reorder, insert, delete and Needs You change animates,
/// live ones from the Mac too; a change outside the rows on screen never moves them. Off, the list is
/// today's: a reorder waits for the scroll to rest, and nothing animates under a moving list.
public enum WorkspacesLiveStructure {
    /// `devswitch.workspaces.liveStructure`: `off` (the default) or `on`.
    public static let switchName = "workspaces.liveStructure"

    /// Whether the switch is on. Builds without the Developer page remove every stored switch at
    /// launch, so this is off there. DEBUG builds also take `CMUX_MOBILE_LIST_LIVE_STRUCTURE=1` from
    /// the environment: the list rig's `-ls` cases (`cmux-next-ios-sim.sh listperf`) launch with it.
    public static var isOn: Bool {
        #if DEBUG
        if rigOn { return true }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.keyPrefix + switchName) == "on"
    }

    #if DEBUG
    /// Read once: every apply asks `isOn`.
    private static let rigOn = ProcessInfo.processInfo.environment["CMUX_MOBILE_LIST_LIVE_STRUCTURE"] == "1"
    #endif
}
