public import AppKit
import CmuxNextDesignTokens

extension NSWindow {
    /// Whether other windows hide all of this one now, from the window server's own window list, not its occlusion report
    /// (`occlusionState`), which can call a window in plain sight covered for tens of seconds. A window that is not on
    /// screen is behind nothing.
    ///
    /// Read it to check a "covered" report, not alone: a window in front counts by its frame, even one that draws
    /// nothing there. Its own child windows, faint windows and system chrome never count (``BackdropCoverage``). One
    /// round trip to the window server, so call it on an event, never on a frame.
    public var isBehindOtherWindows: Bool { isBehind(BackdropCoverage.windows(above: windowNumber)) }

    func isBehind(_ above: [BackdropCoverage.Window]) -> Bool {
        // A window at any level hides what is under it (the wallpaper's rest counts normal windows only).
        let above = above.map { window in
            var window = window
            window.layer = 0
            return window
        }
        return BackdropCoverage.covered(BackdropVideoView.screenFrame(frame), by: above,
                                        ignoring: BackdropVideoView.descendants(of: self)) >= 1
    }
}
