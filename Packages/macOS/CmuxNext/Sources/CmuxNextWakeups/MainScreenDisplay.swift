public import AppKit
public import QuartzCore

/// The display of the main screen (`NSScreen.main`, the key window's screen) without asking the Window Server on
/// every read.
///
/// `NSScreen.main` is not a stored value: each read asks the Window Server which windows are on the active space
/// (`_NSApplicationWindowsAllowedOnSpace` -> `SLSWindowServerClientSpaceCopyOwners`, a synchronous round trip on
/// the calling thread). ``FrameScheduler`` asked on every client activation (each `FrameBatchQueue.enqueue` while
/// its link was paused): 57 of the main thread's 3,133 samples in a steady 1,451-workspace session (NIGHTLY
/// 84804ba3201f, 2026-12-06), and 11 stalls of 51 to 526 ms in six minutes while the Window Server was slow to
/// answer.
///
/// While the app has a key window the main screen is that window's screen, which AppKit keeps on the window
/// (`NSWindow.screen`): no round trip and nothing kept here. With no key window (the app is in the background, or
/// has no window) the main screen follows the display the person works on in another app, and nothing tells the
/// app when it moves: `NSScreen.main` is then asked at most once per ``agelessLimit``.
@MainActor
public final class MainScreenDisplay {
    /// How old the answer of `NSScreen.main` may get while the app has no key window.
    public static let agelessLimit: CFTimeInterval = 1

    private let keyWindowDisplay: @MainActor () -> CGDirectDisplayID?
    private let mediaTime: @MainActor () -> CFTimeInterval
    private let read: @MainActor () -> CGDirectDisplayID?
    /// The last answer of `read` and when it was given; nil before the first.
    private var kept: (display: CGDirectDisplayID?, at: CFTimeInterval)?
    /// Times the main screen was asked of AppKit (one Window Server round trip each): what a test counts.
    public private(set) var reads = 0

    /// - Parameters:
    ///   - keyWindowDisplay: The display of the key window's screen; nil with no key window, or one on no screen.
    ///   - mediaTime: The clock of the age (`CACurrentMediaTime`).
    ///   - read: Asks AppKit for the main screen's display (tests count and answer it).
    public init(keyWindowDisplay: @escaping @MainActor () -> CGDirectDisplayID? = { MainScreenDisplay.id(of: NSApp?.keyWindow?.screen) },
                mediaTime: @escaping @MainActor () -> CFTimeInterval = { CACurrentMediaTime() },
                read: @escaping @MainActor () -> CGDirectDisplayID? = { MainScreenDisplay.id(of: NSScreen.main ?? NSScreen.screens.first) }) {
        self.keyWindowDisplay = keyWindowDisplay
        self.mediaTime = mediaTime
        self.read = read
    }

    /// The main screen's display now; nil with no screen.
    public var id: CGDirectDisplayID? {
        if let display = keyWindowDisplay() { return display }
        let now = mediaTime()
        if let kept, now - kept.at < Self.agelessLimit { return kept.display }
        reads += 1
        let display = read()
        kept = (display, now)
        return display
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
