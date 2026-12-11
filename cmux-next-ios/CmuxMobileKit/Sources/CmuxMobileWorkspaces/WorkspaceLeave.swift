#if os(iOS)
import CmuxMobileModel
import UIKit

/// `devswitch.shell.backRoute` `direct`: a workspace screen's Back button pops in the tap's own frame.
///
/// Today Back empties the stack's path. SwiftUI updates for the new path first (35 to 42 ms of
/// main-thread CPU, the open bench 2026-12-11), and the navigation controller starts the pop in
/// the frame after, inside the root tab bar's show (39 to 58 ms): two heavy frames before
/// anything moves. `direct` asks the navigation controller itself, as the system's back swipe
/// does: the pop starts in the tap's frame, `willPop` tells the shell so the tab bar shows with
/// it, and SwiftUI writes the path when the pop has landed, with nothing moving.
@MainActor
public enum WorkspaceLeave {
    /// Read once a launch.
    public static let isDirect = DevSwitch.shellBackRoute.current() == "direct"
    /// Told as a direct pop starts (set by the shell: the root tab bar shows with the pop).
    public static var willPop: (@MainActor () -> Void)?

    /// Pops the workspace screen on top of its stack. False with the route `path`, with no such
    /// screen right over the list, or while a push or pop runs: the caller empties the path, as today.
    public static func popNow() -> Bool {
        guard isDirect, let top = WorkspaceBackSwipe.Controller.top else { return false }
        return top.popDirect()
    }
}
#endif
