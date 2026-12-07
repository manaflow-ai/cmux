public import AppKit

/// Pixels per point for a view that is in no window yet, from values AppKit keeps in the app: the scale of the key
/// window's screen, else of the first screen. It never asks the Window Server.
///
/// Views read `window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor`. `NSScreen.main` is not a stored
/// value: with more than one display each read asks the Window Server which windows are on the active space
/// (`_NSApplicationWindowsAllowedOnSpace` -> `SLSWindowServerClientSpaceCopyOwners`, a synchronous round trip on
/// the main thread), and a view is measured and drawn before it has a window whenever a workspace, a tab strip or
/// a toolbar is built: 31 main-thread samples in a launch-time sample of a 1,451-workspace session (NIGHTLY
/// 84804ba3201f, 2026-12-06), under `ChromeLabel.scale`, `OmnibarStyle.scale(of:)`, `ScreenContentView.scale`,
/// `InkCenteredGlyphView.render` and `PaneOverlayView.layoutLayers`.
///
/// The value is a first guess either way: a view gets `viewDidChangeBackingProperties` when it enters a window of
/// another scale. The key window's screen is where a new view of the app is most likely shown.
@MainActor
public struct WindowlessScale {
    private let keyWindowScale: @MainActor () -> CGFloat?
    private let firstScreenScale: @MainActor () -> CGFloat?
    /// RED BRANCH ONLY: the base's read of `NSScreen.main`, behind a seam so a test can count it.
    private let mainScreenScale: @MainActor () -> CGFloat?

    /// - Parameters:
    ///   - keyWindowScale: The scale of the key window's screen; nil with no key window, or one on no screen.
    ///   - firstScreenScale: The scale of the first screen; nil with no screen.
    public init(keyWindowScale: @escaping @MainActor () -> CGFloat? = { NSApp?.keyWindow?.screen?.backingScaleFactor },
                firstScreenScale: @escaping @MainActor () -> CGFloat? = { NSScreen.screens.first?.backingScaleFactor },
                mainScreenScale: @escaping @MainActor () -> CGFloat? = { NSScreen.main?.backingScaleFactor }) {
        self.mainScreenScale = mainScreenScale
        self.keyWindowScale = keyWindowScale
        self.firstScreenScale = firstScreenScale
    }

    /// The scale now; nil with no screen (a headless launch: the caller's own default stands).
    public var value: CGFloat? { mainScreenScale() } // RED BRANCH ONLY: the base's behavior, not the fix

    /// The app's scale for a view in no window; nil with no screen.
    public static var current: CGFloat? { WindowlessScale().value }
}
