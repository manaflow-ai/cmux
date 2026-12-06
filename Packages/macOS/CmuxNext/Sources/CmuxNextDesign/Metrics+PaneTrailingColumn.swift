public import CoreGraphics

extension Metrics {
    /// Distance from a pane's trailing edge to the center of its last control: the tab bar's last
    /// button (`PaneToolbarView`: a pin or Exit Zoom) and the browser toolbar's ⋮ (More) share it, one column.
    ///
    /// Lawrence msg 19627: "the three vertical dots, there are 2 of them, and they are different
    /// sizes". The column is the browser toolbar's (its pill-line inset, ``paneChromeInset``, plus
    /// half a toolbar button), never inside the tab bar ⋮'s own corner gap (its button centered in the
    /// strip's height, as far from the trailing edge as from the top).
    public static var paneTrailingControlCenter: CGFloat {
        memo.core.value("tokens.chrome_pane_trailing_control_center",
                        ["paneChromeInset": paneChromeInset, "tabStripHeight": tabStripHeight, "tabHeight": tabBarControlSide],
                        else: paneChromeInset + tabBarControlSide / 2)
    }
}
