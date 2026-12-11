import AppKit

/// What onboarding does to the Dock and menu bar while the stage is in front.
/// Use `.autoHideDock` + `.autoHideMenuBar` instead of `.hideDock`: in AppKit, `.hideDock` disables
/// `NSWindow.performMiniaturize:` and turns the yellow minimize traffic light grey across the entire app,
/// while `StageLayer.backdrop` (above `.statusBar`) still covers the Dock and menu bar edge-to-edge.
/// At every hand-off (System Settings, a browser, a prompt), on finish and on skip the person's own options
/// come back. AppKit applies an app's options only while it is active, so a quit or a crash restores them.
nonisolated enum StagePresentation {
    /// The options the stage sets while it is in front.
    static let stage: NSApplication.PresentationOptions = [.autoHideDock, .autoHideMenuBar]

    /// Every option onboarding ever sets, including `.hideDock` / `.hideMenuBar` from earlier builds. Never saved as the person's own.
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
