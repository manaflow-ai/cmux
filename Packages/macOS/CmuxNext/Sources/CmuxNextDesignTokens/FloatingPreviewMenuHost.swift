/// What the menu bar reads and runs for the floating Computer Use preview.
public struct MenuBarFloatingPreview {
    /// Nil while `computerUse.floatingPreview` is off (no row), else whether the panel shows now.
    public var shown: @MainActor () -> Bool?
    /// Shows or hides the panel (the row's Show or Hide Floating Preview).
    public var setShown: @MainActor (Bool) -> Void

    public init(shown: @escaping @MainActor () -> Bool?, setShown: @escaping @MainActor (Bool) -> Void) {
        self.shown = shown
        self.setShown = setShown
    }
}

/// Host contract for the menu bar extra (`MenuBarExtra`) that exposes the floating Computer Use preview toggle.
@MainActor
public protocol FloatingPreviewMenuHost: AnyObject {
    var floatingPreview: MenuBarFloatingPreview? { get set }
}
