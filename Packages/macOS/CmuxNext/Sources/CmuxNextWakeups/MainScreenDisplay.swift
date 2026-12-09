public import AppKit

/// The display a screen ``FrameScheduler`` runs its link on, from values AppKit keeps in the app: it never asks
/// the Window Server.
///
/// The scheduler used `NSScreen.main`, which is not a stored value: with more than one display each read asks the
/// Window Server which windows are on the active space (`_NSApplicationWindowsAllowedOnSpace` ->
/// `SLSWindowServerClientSpaceCopyOwners`, a synchronous round trip on the calling thread). It asked on every
/// client activation (each `FrameBatchQueue.enqueue` while its link was paused): 57 of the main thread's 3,133
/// samples in a steady 1,451-workspace session (NIGHTLY 84804ba3201f, 2026-12-06, two displays), and 11 stalls of
/// 51 to 526 ms in six minutes while the Window Server was slow to answer.
///
/// The display is the key window's (`NSWindow.screen`, which AppKit keeps on the window and changes with
/// `didChangeScreenNotification`). With no key window (the app is in the background) it is the display the key
/// window was on last, while that display is still connected; before any window was key it is the first screen.
/// A background app's link so stays on the display of its own windows. `NSScreen.main` would follow the display
/// the person works on in another app, which no frame of this app is shown on.
@MainActor
public final class MainScreenDisplay {
    private let keyWindowDisplay: @MainActor () -> CGDirectDisplayID?
    private let displays: @MainActor () -> [CGDirectDisplayID]
    /// The display the key window was on at the last read that had one.
    private var last: CGDirectDisplayID?

    /// - Parameters:
    ///   - keyWindowDisplay: The display of the key window's screen; nil with no key window, or one on no screen.
    ///   - displays: The connected displays, the primary first (`NSScreen.screens`).
    public init(keyWindowDisplay: @escaping @MainActor () -> CGDirectDisplayID? = { MainScreenDisplay.id(of: NSApp?.keyWindow?.screen) },
                displays: @escaping @MainActor () -> [CGDirectDisplayID] = { NSScreen.screens.compactMap(MainScreenDisplay.id(of:)) }) {
        self.keyWindowDisplay = keyWindowDisplay
        self.displays = displays
    }

    /// The display now; nil with no screen.
    public var id: CGDirectDisplayID? {
        if let display = keyWindowDisplay() {
            last = display
            return display
        }
        let connected = displays()
        if let last, connected.contains(last) { return last }
        return connected.first
    }

    /// The screen of ``id``, for a display link: a link made for it is for the display ``id`` names, so the two
    /// never disagree (a link compared with another display would be made again on every activation).
    public var screen: NSScreen? {
        let display = id
        return NSScreen.screens.first { Self.id(of: $0) == display } ?? NSScreen.screens.first
    }

    /// The display id of `screen`.
    public static func id(of screen: NSScreen?) -> CGDirectDisplayID? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
