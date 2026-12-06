/// What a user run of an action does while a window of a kind is key
/// (plans/cmux-next/windows.md, "One keyboard table").
public nonisolated enum WindowKeyBehavior: Equatable, Sendable {
    /// The action runs as usual (against the last main window's focus).
    case run
    /// Close the root window as its close button does, in the key's turn
    /// (`NSWindow.closeFromCloseKey()`; its delegate may decline).
    case closeWindow
    /// Nothing runs and nothing beeps: a sheet or panel over a window of
    /// its own got a close shortcut.
    case consume
    /// The menu item is off and a run is refused with the reason.
    case disabled(reason: String)
}
