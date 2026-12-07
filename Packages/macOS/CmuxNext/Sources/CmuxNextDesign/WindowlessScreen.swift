public import AppKit

/// A fact of the screen the app is on, for a caller with no window to ask: read from the key window's screen, else
/// from the first screen. Both are values AppKit keeps in the app; it never asks the Window Server.
///
/// The usual fallback, `NSScreen.main`, is not a stored value: with more than one display each read asks the Window
/// Server which windows are on the active space (`_NSApplicationWindowsAllowedOnSpace`, a synchronous round trip on
/// the main thread; cmux#76382). ``WindowlessScale`` is this rule for a view's scale. This one is for the reads
/// that recur while the app runs: the display rate of an agent pane that is in no window (asked by its page), the
/// rate of a paint hold, and the desktop wallpaper watch's main screen, read every 5 s while a window shows the
/// desktop.
@MainActor
public struct WindowlessScreen<Value> {
    private let keyWindowValue: @MainActor () -> Value?
    private let firstScreenValue: @MainActor () -> Value?
    /// RED BRANCH ONLY: the base's read of `NSScreen.main`, behind a seam so a test can count it.
    private let mainScreenValue: @MainActor () -> Value?

    /// `read` of the key window's screen, else of the first screen.
    public init(_ read: @escaping @MainActor (NSScreen) -> Value?) {
        self.init(keyWindowValue: { NSApp?.keyWindow?.screen.flatMap(read) }, firstScreenValue: { NSScreen.screens.first.flatMap(read) },
                  mainScreenValue: { NSScreen.main.flatMap(read) })
    }

    /// - Parameters:
    ///   - keyWindowValue: The fact of the key window's screen; nil with no key window, or one on no screen.
    ///   - firstScreenValue: The fact of the first screen; nil with no screen.
    public init(keyWindowValue: @escaping @MainActor () -> Value?, firstScreenValue: @escaping @MainActor () -> Value?,
                mainScreenValue: @escaping @MainActor () -> Value?) {
        self.mainScreenValue = mainScreenValue
        self.keyWindowValue = keyWindowValue
        self.firstScreenValue = firstScreenValue
    }

    /// The fact now; nil with no screen (a headless launch: the caller's own default stands).
    public var value: Value? { mainScreenValue() } // RED BRANCH ONLY: the base's behavior, not the fix
}
