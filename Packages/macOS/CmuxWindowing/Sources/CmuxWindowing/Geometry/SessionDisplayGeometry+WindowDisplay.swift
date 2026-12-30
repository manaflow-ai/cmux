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
        let frame = windowFrame.standardized
        // A degenerate frame says nothing about where the window is.
        guard frame.origin.x.isFinite,
              frame.origin.y.isFinite,
              frame.width.isFinite,
              frame.height.isFinite else {
            return false
        }
        let homeArea = Self.visibleArea(of: frame, on: home)
        return contains { display in
            !Self.isSameDisplay(display, home)
                && Self.visibleArea(of: frame, on: display) > homeArea
        }
    }

    /// Displays of one live set are told apart by id when both have one, and
    /// by frame otherwise: two displays never share a frame unless mirrored.
    private static func isSameDisplay(
        _ lhs: SessionDisplayGeometry,
        _ rhs: SessionDisplayGeometry
    ) -> Bool {
        if let lhsID = lhs.displayID, let rhsID = rhs.displayID {
            return lhsID == rhsID
        }
        return lhs.frame.equalTo(rhs.frame)
    }

    private static func visibleArea(
        of windowFrame: CGRect,
        on display: SessionDisplayGeometry
    ) -> CGFloat {
        let intersection = windowFrame.intersection(display.visibleFrame)
        guard !intersection.isNull,
              intersection.width.isFinite,
              intersection.height.isFinite else {
            return 0
        }
        return intersection.width * intersection.height
    }
}
