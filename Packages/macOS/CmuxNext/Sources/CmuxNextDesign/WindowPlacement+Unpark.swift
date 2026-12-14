public import AppKit

// A parked side copy (`side-instance.sh launch`, so `cmux app try`) runs with `CMUX_NEXT_NO_ACTIVATE=1` and its windows
// on the test screen, the "cmux parked windows" display no person looks at. Its SIM icon still shows in the Dock, so a
// person can click it: the copy then shows nothing where they look. A reopen (a Dock click, an open of the running
// app) is the person taking the copy over: its windows come to their screen and it acts as any app from then on.
extension WindowPlacement {
    /// Ends a parked launch for the rest of the run, on the person's reopen: every shown titled window on the test
    /// screen (front first) moves to the first other screen (``unparkedFrames(_:parked:visible:)``), no later window
    /// opens on the test screen (``testScreen`` is nil), and the app activates and takes the keys again
    /// (``noActivate`` off, activation no longer refused). False, with nothing changed, outside a parked launch.
    public static func unparkForPerson() -> Bool {
        guard noActivate, let test = testScreen else { return false }
        let screens = NSScreen.screens
        // Only the park display hides windows: a test screen the person sees (a screenshot launch's) keeps them.
        guard let park = screenIndex(test: test, parent: nil, count: screens.count),
              isParkDisplay(screens[park].localizedName),
              let target = screens.indices.first(where: { $0 != park }) else { return false }
        testScreen = nil // shell windows keep no frame on the test screen from now on (`containedOnTestScreen`)
        noActivate = false
        (NSApp as? any ActivationRefusing)?.refusesActivation = false
        // Minimized windows come along (they would come back on the park display); a full screen window keeps its Space.
        let windows = NSApp.orderedWindows.filter {
            ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.titled) && !$0.styleMask.contains(.fullScreen)
        }
        let frames = unparkedFrames(windows.map(\.frame), parked: screens[park].frame, visible: screens[target].visibleFrame)
        for (window, frame) in zip(windows, frames) { if let frame { window.setFrame(frame, display: true) } }
        NSApp.activate() // focus-route: the person reopened the copy (a Dock click on its icon)
        return true
    }

    /// The name `scripts/cmux-next/park-display.m` gives the park display.
    public nonisolated static let parkDisplayName = "cmux parked windows"

    /// Whether a screen with this `localizedName` is the park display.
    public nonisolated static func isParkDisplay(_ name: String) -> Bool { name == parkDisplayName }

    /// Where a parked copy's windows go on the person's reopen: each window on the park screen (`parked`, the test
    /// screen's frame) moves to `visible`, a screen the person sees, keeping its size (shrunk to fit), centered and
    /// cascaded in order. A window on no part of `parked` keeps its frame (nil), and so does every window when
    /// `parked` is that screen (nothing was hidden).
    public nonisolated static func unparkedFrames(_ frames: [CGRect], parked: CGRect, visible: CGRect) -> [CGRect?] {
        guard !parked.intersects(visible) else { return frames.map { _ in nil } }
        var moved = 0
        return frames.map { frame in
            guard frame.intersects(parked) else { return nil }
            defer { moved += 1 }
            return self.frame(size: frame.size, parentFrame: nil, visible: visible, cascade: moved)
        }
    }
}
