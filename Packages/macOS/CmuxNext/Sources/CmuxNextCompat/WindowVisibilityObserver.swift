#if canImport(AppKit)
public import AppKit

/// Follows a window's occlusion: the tab strip's busy indicators spin only while the window is on
/// screen and not fully covered (cx-qtgj2), as the sidebar list pauses its rows; a Mac Screen tab
/// counts as hidden while its window is not on screen, so its stream ends after the hidden grace.
/// Shaped like `WindowMainObserver`: the block captures only `self`.
@MainActor
public final class WindowVisibilityObserver {
    public private(set) var isVisible = true
    private weak var window: NSWindow?
    private var onChange: (Bool) -> Void = { _ in }
    private var observer: MainActorObservation?

    public init() {}

    /// Starts following `window` (nil stops) and reports its current state.
    public func observe(_ window: NSWindow?, onChange: @escaping (Bool) -> Void) {
        observer = nil
        self.window = window
        self.onChange = onChange
        guard let window else { return }
        changed()
        observer = MainActorObservation(NSWindow.didChangeOcclusionStateNotification, object: window) { [weak self] in
            self?.changed()
        }
    }

    private func changed() {
        guard let window else { return }
        isVisible = window.occlusionState.contains(.visible)
        onChange(isVisible)
    }
}
#endif
