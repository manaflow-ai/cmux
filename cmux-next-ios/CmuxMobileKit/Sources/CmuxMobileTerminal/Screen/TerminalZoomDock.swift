#if os(iOS)
import Foundation

/// A terminal page's dock (the key row, the composer, the Jump to bottom row) while the tab zoom
/// has the page.
///
/// A terminal's grid card is a still of the page's rows with no dock (`TerminalStillPlan`). The
/// page that shrank onto that card kept its dock: it rode the bottom of the shrinking page, sat
/// on the card's bottom edge as the zoom landed, and went in one frame when the still took the
/// card; on the way back it was there whole in the frame the page started to grow, or the frame
/// the page took its card's place (2026-12-15). The dock now fades out as the page starts to
/// shrink and fades in as it starts to grow or is shown, as Safari's bottom bar does, so the
/// page that lands on a card is that card's still and nothing swaps at either end of the zoom.
public struct TerminalZoomDock: Equatable, Sendable {
    /// What the tab zoom did with the page.
    public enum Event: Sendable {
        /// The grid is about to open from this page (`TabsDataSource.overviewWillAppear`).
        case gridOpens
        /// A zoom from the grid heads to a page (`overviewLeavingChanged(true)`).
        case headsToPage
        /// That zoom was turned back to the grid before it landed (`overviewLeavingChanged(false)`).
        case turnedBackToGrid
        /// A page covers the grid (`overviewVisibilityChanged(false)`): also a pinch let go short
        /// of the grid, which never heads to a page.
        case gridCovered
        /// The page is settled and takes input.
        case takesInput
    }

    /// The dock's fade as the page starts to shrink (seconds): gone well before the zoom lands.
    public static let fadeOut = 0.12
    /// The dock's fade as the page starts to grow (seconds): whole as the zoom lands.
    public static let fadeIn = 0.2

    /// The dock is not drawn.
    public private(set) var away = false

    public init() {}

    /// Takes `event`; true when the dock's state changed.
    public mutating func take(_ event: Event) -> Bool {
        let next: Bool
        switch event {
        case .gridOpens, .turnedBackToGrid: next = true
        case .headsToPage, .gridCovered, .takesInput: next = false
        }
        guard next != away else { return false }
        away = next
        return true
    }

    /// The fade to the state `away` (seconds).
    public static func fade(away: Bool) -> Double { away ? fadeOut : fadeIn }
}
#endif
