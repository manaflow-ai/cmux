import AppKit

/// What onboarding does to the Dock and menu bar (Leo: "the dock sometimes opening there in the immersive
/// onboarding... is that ok? or do we want to adjust that too?"). While the stage is in front they are hidden
/// outright (`.hideDock`, `.hideMenuBar`), not auto-hidden, so a pointer at the screen edge no longer pulls the
/// Dock up over the stage. At every hand-off (System Settings, a browser, a prompt), on finish and on skip the
/// person's own options come back. AppKit applies an app's options only while it is active, so a quit or a crash
/// gives the Dock back on its own.
nonisolated enum StagePresentation {
    /// The options the stage sets while it is in front.
    static let stage: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar]

    /// Every option onboarding ever sets, including the auto-hide pair earlier builds used. Never saved as the person's own.
    static let owned: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar, .autoHideDock, .autoHideMenuBar]

    /// The person's options, read before onboarding changes anything.
    static func personal(from current: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        current.subtracting(owned)
    }

    /// The options to apply now: the stage's while it is in front and nothing is handed off, the person's otherwise.
    static func target(
        stageInFront: Bool,
        saved: NSApplication.PresentationOptions?,
        current: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        stageInFront ? stage : (saved ?? personal(from: current))
    }
}
// devbuild warm-path measurement 1
// devbuild warm-path measurement 2
