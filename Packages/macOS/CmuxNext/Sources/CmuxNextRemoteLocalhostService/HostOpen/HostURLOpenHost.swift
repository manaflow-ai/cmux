public import Foundation

/// The app's side of host-requested opens (``HostURLOpens``): where a page that a program on a remote computer asks
/// for goes, and the facts and toasts that only the app holds. ``open(url:machineID:fromTerminal:tab:)`` is the one
/// sink of a page: change it alone when browser tabs bind to their computer another way.
@MainActor
public protocol HostURLOpenHost: AnyObject {
    /// Opens `url` in a cmux browser tab of computer `machineID`, beside terminal `terminal`'s tab `tab`, without
    /// focus; false when nothing opened. Never in another browser of this Mac: a page there reaches this Mac's own
    /// loopback.
    func open(url: URL, machineID: String, fromTerminal terminal: String, tab: String) -> Bool
    /// Seconds since the person's last key in tab `tab` of computer `machineID`; nil: none.
    func attendedSecondsAgo(machineID: String, tab: String) -> Double?
    /// Shows `message` as a toast with an Open button that runs `open`. It takes no focus.
    func holdHostOpen(_ message: String, open: @escaping @MainActor () -> Void)
    /// Shows `message` as a toast with no button, also when no action of the person raised it: the person's program
    /// on that computer waits on what it says. It takes no focus.
    func refuseHostOpen(_ message: String)
}
