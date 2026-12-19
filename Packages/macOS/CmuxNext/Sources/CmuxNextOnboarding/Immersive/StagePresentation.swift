import AppKit

/// Presentation options for onboarding's Theater Window.
/// The Theater Window stays inside `screen.visibleFrame` at standard `.normal` window level and
/// never hides or auto-hides the macOS Dock or Menu Bar. Any legacy hide/auto-hide options left
/// from an older build are still stripped when restoring the person's own options.
nonisolated enum StagePresentation {
    /// The Theater Window never hides or auto-hides the Dock or Menu Bar.
    static let stage: NSApplication.PresentationOptions = []

    /// Legacy options onboarding previously touched, plus macOS-managed full-screen options so
    /// another native full-screen window's flags are never saved and written back manually.
    static let owned: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar, .autoHideDock, .autoHideMenuBar, .fullScreen, .autoHideToolbar]

    /// The person's options, read before onboarding runs.
    static func personal(from current: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        current.subtracting(owned)
    }

    /// Preserves the person's own presentation options (and `.fullScreen` whenever another window
    /// in the app owns a native macOS Full-Screen Space) without ever hiding the Dock or Menu Bar.
    static func target(
        stageInFront: Bool,
        saved: NSApplication.PresentationOptions?,
        current: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        if current.contains(.fullScreen) {
            return current
        }
        let _ = stageInFront
        return saved ?? personal(from: current)
    }
}
