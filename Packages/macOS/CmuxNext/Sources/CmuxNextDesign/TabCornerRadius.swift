public import CoreGraphics
import Foundation

/// The one tab shape: every tab pill, the strip's + and a tab's hover card share
/// `tabCornerRadius`, concentric with the card the strip sits in, in every window style
/// (Lawrence 2026-10-29: "i dont think both the tab roundness matches the bg pane roundness";
/// 2026-11-04: one radius setting for tabs and panes, inner = outer minus padding).
///
/// A shape nested in a rounded corner reads as part of it only when it is concentric: its
/// radius is the outer radius less the gap between the two. A top-row pane's first pill sits
/// `tabStripCardInset` points in from the card's top and leading edges (the same gap on both,
/// `PaneChromeMetrics`), so its radius is the card's less that inset.
extension Metrics {
    /// This Mac's titled-window corner radius (``standardWindowCornerRadius(macOSMajor:)``): what
    /// `NSWindow.frameCornerRadius` returns when AppKit reports none, and the window corner the
    /// curved main pane, and so the tabs, are concentric with. A fullscreen window has square
    /// corners; the main pane and the tabs keep the windowed radius there, so a fullscreen toggle
    /// never reshapes every tab.
    public static var standardWindowCornerRadius: CGFloat {
        standardWindowCornerRadius(macOSMajor: runningMacOSMajor)
    }

    /// The running macOS major version, read once (it cannot change while the app runs).
    private static let runningMacOSMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    /// The corner radius of a titled window on macOS `macOSMajor`, as AppKit draws it (cmux-design-core's
    /// `tokens.chrome_window_corner`: 16 pt from macOS 26 on, 10 pt on 11 through 15). Lawrence 2026-11-07: "we are
    /// not concentric with macos window ... make it all concentric with macos windows by default".
    public static func standardWindowCornerRadius(macOSMajor: Int) -> CGFloat {
        windowCorner(macOSMajor: macOSMajor, reported: nil)["standard"] ?? 10
    }

    /// The corner radius AppKit draws for a titled window that reports `reported` (`_cornerRadius`, nil when it
    /// reports none) on macOS `macOSMajor`: the reported one from macOS 26, else the drawn
    /// ``standardWindowCornerRadius(macOSMajor:)`` (AppKit reports 12 pt but draws 10 pt on 15.7.4, 2026-11-08).
    public static func drawnWindowCornerRadius(reported: CGFloat?, macOSMajor: Int) -> CGFloat {
        windowCorner(macOSMajor: macOSMajor, reported: reported)["drawn"] ?? reported ?? 10
    }

    private static func windowCorner(macOSMajor: Int, reported: CGFloat?) -> [String: CGFloat] {
        memo.core.value("tokens.chrome_window_corner", ["macosMajor": CGFloat(macOSMajor), "reported": reported], else: [:])
    }

    /// The radius of the rounded card whose top-leading corner a top-row pane's tab strip sits
    /// in: the pane's own card under Floating Panes, else the curved main pane's card when no
    /// outline runs under the strip. Nil when that corner is square or outlined (the first pill
    /// then starts on the outline, not inside a curve).
    public static var tabStripCardRadius: CGFloat? {
        if floatingPanes { return paneCornerRadius > 0 ? paneCornerRadius : nil }
        guard mainPaneCurved, paneBorder == .none else { return nil }
        let radius = mainPaneCornerRadius(windowCornerRadius: standardWindowCornerRadius)
        return radius > 0 ? radius : nil
    }

    /// Points from the card's top (and leading) edge to the first tab pill: the pane padding
    /// between the card and the strip (none under Floating Panes, where the card is the padded
    /// cell) plus the pill's inset in the strip (`layout.cornerPadding` when set), on the 2x
    /// pixel grid.
    public static var tabStripCardInset: CGFloat { PaneChromeMetrics.currentResolved(scale: 2).tabGap }

    /// Corner radius of every tab pill, the strip's + and a tab's hover card: Chrome's tab radius
    /// on the tab's height (``chromeRowCornerRadius(height:)``; Lawrence 2026-11-11, "same roundness
    /// as chrome"), whose card rounds from it (``chromeRowConcentricCardRadius(windowCornerRadius:)``),
    /// so the pill stays concentric with it; the flush corner's strip sits on the frame, above its card.
    /// With a radius the person set, Floating Panes (``usesChromeRowCorner`` false) or a card that does
    /// not round from the tabs (no gutter), concentric with the rounded card the strip sits in
    /// (``tabStripCardRadius``, else the one outer ``cornerRadius`` where the strip's corner is square
    /// or outlined): that radius less ``tabStripCardInset`` (``ConcentricCorners``). At most half the
    /// tab's height. The sidebar's workspace rows and the omnibar read this radius too, so a row and
    /// the bar are as round as a tab.
    /// The browser's tab corner on a tab ``tabHeight`` tall: the density's `tabCornerRadius` (Helium's 8 at Default,
    /// Chrome's 10 at Comfortable), else Chrome's ratio (``chromeRowCornerRadius(height:)``). The card a pill strip
    /// nests in rounds from it (``chromeRowConcentricCardRadius(windowCornerRadius:)``).
    public static var chromeTabCornerRadius: CGFloat { densityToken("tabCornerRadius") ?? chromeRowCornerRadius(height: tabHeight) }

    public static var tabCornerRadius: CGFloat {
        let corners = Metrics.corners
        // Chrome's ratio at every density, whether or not the card rounds from the tabs (Lucas 2026-11-13: the same
        // roundness, in proportion, at every density; a large density's card capped at the window's radius made the
        // tabs and rows fall back to the card's nested corner, flatter than the ratio).
        if usesChromeRowCorner {
            return corners.radius(fitting: CGSize(width: tabHeight, height: tabHeight), radius: chromeTabCornerRadius)
        }
        let outer = tabStripCardRadius ?? corners.outer
        return corners.radius(fitting: CGSize(width: tabHeight, height: tabHeight),
                              radius: corners.nested(in: outer, inset: tabStripCardInset))
    }
}
