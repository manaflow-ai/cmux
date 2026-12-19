import CoreGraphics

/// The detail container's top edge, measured outside the owned bar's inset.
struct WorkspaceOwnedBarContainerTop: Equatable {
    /// The window y-coordinate where the container's safe area begins, which
    /// is where the owned bar sits before any placement adjustment.
    let barTop: CGFloat
    /// The container's top safe-area inset.
    let topInset: CGFloat
    /// The container's reported top-trailing corner inset.
    let topTrailingCorner: CGSize

    static let zero = WorkspaceOwnedBarContainerTop(barTop: 0, topInset: 0, topTrailingCorner: .zero)
}

/// The owned bar row's unraised position, in window coordinates.
struct WorkspaceOwnedBarRowSpan: Equatable {
    /// Where the row's top sits before placement: the container's safe-area top.
    let top: CGFloat
    /// The row's physical left edge, before its own horizontal padding.
    let minX: CGFloat
    /// The row's physical right edge, before its own horizontal padding.
    let maxX: CGFloat

    /// Whether this span was measured for the container's current layout.
    /// The reader covers the container from the window's top edge, so the
    /// span's top equals the container's current top safe-area inset.
    func matches(_ container: WorkspaceOwnedBarContainerTop) -> Bool {
        abs(top - container.topInset) <= 0.5
    }
}

/// Where the workspace detail bar sits on a phone split layout.
///
/// With the sidebar hidden, the bar can rise into a status band whose system
/// content occupies only the trailing corner (the unfolded iPhone Duo in
/// portrait reports an 82 pt top inset while the time and connection
/// indicators sit in its top-trailing corner); the bar keeps its trailing
/// controls clear of that corner. With the sidebar shown, the bar lines up
/// with the sidebar's system toolbar row and matches its control height.
/// Any other shape leaves the bar below the safe area.
struct WorkspaceOwnedBarStatusBand: Equatable {
    /// How far the bar rises from its safe-area position; negative lowers it.
    let raise: CGFloat
    /// Extra trailing room that keeps the bar clear of the corner content.
    let trailingClearance: CGFloat
    /// Extra leading room; set when a right-to-left layout puts the corner
    /// content on the bar's leading edge.
    var leadingClearance: CGFloat = 0
    /// Extra height above and below each control, matching the system
    /// toolbar's glass group (a 44 pt control draws a 48 pt group).
    var controlOutset: CGFloat = 0

    static let none = WorkspaceOwnedBarStatusBand(raise: 0, trailingClearance: 0)

    /// The system toolbar's glass group rim around a 44 pt control.
    static let sidebarRowControlOutset: CGFloat = 2

    /// - Parameters:
    ///   - topInset: The container's top safe-area inset.
    ///   - topTrailingCorner: The container's reported top-trailing corner inset.
    ///   - barHeight: The bar's full height, including its vertical padding.
    /// - Returns: The bar placement, or ``none`` when the band can't hold the bar.
    static func placement(
        topInset: CGFloat,
        topTrailingCorner: CGSize,
        barHeight: CGFloat
    ) -> WorkspaceOwnedBarStatusBand {
        // The corner must account for the whole band; otherwise something
        // other than the trailing status content owns the top edge.
        guard topInset >= barHeight,
              topTrailingCorner.width > 0,
              topTrailingCorner.height >= topInset - 1 else {
            return .none
        }
        return WorkspaceOwnedBarStatusBand(
            raise: barHeight,
            trailingClearance: topTrailingCorner.width
        )
    }

    /// Places the bar inside the system's top bar region (UIKit's
    /// `.bar(onEdge: .top, extent:)`, iOS 27.1), so its controls share the
    /// status items' centre line and stop where the corner content begins.
    /// - Parameters:
    ///   - barRegion: The region for one control's height, in window coordinates.
    ///   - row: The row's unraised top and horizontal span, in window coordinates.
    ///   - rowHeight: The row's full height, including its vertical padding
    ///     and the ``sidebarRowControlOutset`` rim this placement adds.
    ///   - rowHorizontalPadding: The row's own padding on each side, which
    ///     already provides that much of the region's inset.
    ///   - isRightToLeft: Whether the row lays out right to left; the region's
    ///     physical edges then map to the opposite leading and trailing sides.
    /// - Returns: The placement, or `nil` without a usable region.
    static func placement(
        barRegion: CGRect,
        row: WorkspaceOwnedBarRowSpan,
        rowHeight: CGFloat,
        rowHorizontalPadding: CGFloat,
        isRightToLeft: Bool
    ) -> WorkspaceOwnedBarStatusBand? {
        guard !barRegion.isNull, barRegion.width > 0, barRegion.height > 0 else {
            return nil
        }
        let left = max(0, barRegion.minX - row.minX - rowHorizontalPadding)
        let right = max(0, row.maxX - barRegion.maxX - rowHorizontalPadding)
        // A region that leaves the controls no width is not one to sit in.
        guard row.maxX - row.minX - 2 * rowHorizontalPadding - left - right > 0 else {
            return nil
        }
        return WorkspaceOwnedBarStatusBand(
            raise: row.top - (barRegion.midY - rowHeight / 2),
            trailingClearance: isRightToLeft ? left : right,
            leadingClearance: isRightToLeft ? right : left,
            // The system toolbar draws its glass group with this rim, so the
            // bar keeps one height whether or not the sidebar is shown.
            controlOutset: sidebarRowControlOutset
        )
    }

    /// Centers the bar on the sidebar's toolbar row.
    /// - Parameters:
    ///   - rowFrame: The sidebar toolbar toggle's window frame.
    ///   - container: The detail container's top edge.
    ///   - barHeight: The bar's full height with the outset controls.
    /// - Returns: The aligned placement, or `nil` when lining up would move the
    ///   bar into the container's top safe area.
    static func aligned(
        withSidebarRow rowFrame: CGRect,
        container: WorkspaceOwnedBarContainerTop,
        barHeight: CGFloat
    ) -> WorkspaceOwnedBarStatusBand? {
        let alignedTop = rowFrame.midY - barHeight / 2
        // Portrait's sidebar row sits in the status band, where the detail's
        // trailing controls would meet the corner content.
        guard rowFrame.height > 0, alignedTop >= container.barTop - 1 else {
            return nil
        }
        return WorkspaceOwnedBarStatusBand(
            raise: container.barTop - alignedTop,
            trailingClearance: 0,
            controlOutset: sidebarRowControlOutset
        )
    }
}
