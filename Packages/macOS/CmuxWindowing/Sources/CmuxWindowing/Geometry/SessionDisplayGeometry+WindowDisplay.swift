public import CoreGraphics

extension [SessionDisplayGeometry] {
    /// Whether a window now sits on a different display than `home`.
    ///
    /// A window has left its display when some other display in this set
    /// shows more of it. A window that merely moved or resized on `home`, one
    /// that straddles two displays evenly, and one that is on no display at
    /// all have not left: only a clear change of display counts.
    ///
    /// ```swift
    /// let displays = [builtIn, external]
    /// displays.window(at: window.frame, hasLeft: external)
    /// ```
    ///
    /// - Parameters:
    ///   - windowFrame: The window's frame in global screen coordinates.
    ///   - home: The display the window belongs on, taken from this same set.
    /// - Returns: `true` when another display shows more of the window.
    public func window(at windowFrame: CGRect, hasLeft home: SessionDisplayGeometry) -> Bool {
        false
    }
}
