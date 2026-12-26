import Foundation

/// The rows a terminal's grid card showed as text, held over its page from the moment the card
/// opened from the grid lands until the page has drawn the Mac's rows.
///
/// A terminal not opened in this launch shows the Mac's screen as text on its card
/// (`TerminalCardContent.screenText`). Its page is made as the zoom lands, attaches then, and
/// draws its first rows some hundreds of milliseconds later. Until then the page showed what a
/// page that waits shows: the card's text was swapped for the skeleton (or a frame saved in an
/// earlier launch) in the landing's frame, then for an empty page with a cursor, then for the
/// rows (2026-12-15). The page now keeps the card's text where the grown card left it, and
/// dissolves it into the rows once a frame with them is on screen. A link that brings no rows
/// within ``cap`` gives the page back to its waiting state, so that state is still seen.
public struct TerminalCardTextHold: Equatable, Sendable {
    /// What the page did since it was made.
    public enum Event: Sendable {
        /// The Mac's rows are in the page's terminal (its replay is parsed, while attached).
        case rowsPlaced
        /// The terminal put a frame on screen.
        case framePresented
        /// ``settle`` passed since the first frame after the rows, with no frame after it.
        case settled
        /// ``cap`` passed since the page was made.
        case capPassed
    }

    /// How long the text may stand in with no rows drawn (seconds): a dead link shows the page's
    /// waiting state after it.
    public static let cap: Double = 2
    /// The dissolve of the text into the rows (seconds): the tab zoom's landing dissolve.
    public static let dissolve: Double = 0.09
    /// How long the first frame after the rows waits for a second one (seconds).
    public static let settle: Double = 0.25

    /// The text is over the page.
    public private(set) var holds = false
    /// The Mac's rows are in the terminal and the frame that shows them is awaited.
    private var rowsPlaced = false
    /// Frames presented since the rows were placed.
    private var frames = 0

    public init() {}

    /// The page is made. It holds what its card showed only for a card opened from the tab grid
    /// that showed the Mac's screen as text or a frame kept of the page (the card of a terminal
    /// not opened in this launch, `TerminalCardContent.savedFrame`); true when it does. A kept
    /// frame was the page's waiting state already, but it went when the rows were parsed, a
    /// frame or two before they were drawn: an empty page with a cursor between the two. A card
    /// with neither showed its loading mark (`TerminalCardContent.placeholder`), and the page
    /// holds that the same way: the mark went at the attach, before any row was drawn.
    public mutating func begin(openedFromGrid: Bool, card: TerminalCardContent) -> Bool {
        holds = openedFromGrid && (card == .screenText || card == .savedFrame || card == .placeholder)
        rowsPlaced = false
        frames = 0
        return holds
    }

    /// One frame was presented after the rows and the next one, or ``settle``, ends the hold.
    public var awaitsNextFrame: Bool { holds && rowsPlaced && frames == 1 }

    /// Takes `event`; true when the hold ends with it.
    ///
    /// The rows end it only once they are on screen: a page whose rows are parsed but not drawn
    /// is an empty page with a cursor. The terminal draws on its own thread, so the first frame
    /// presented after the rows were parsed can be one drawn before them (the cleared screen of
    /// the attach's reset: with Reduce Motion, where the text goes in a cut, that frame showed).
    /// The second frame after the rows is drawn after them, so it ends the hold; a screen that
    /// presents only one ends it ``settle`` later. The cap ends it whatever was drawn.
    public mutating func take(_ event: Event) -> Bool {
        guard holds else { return false }
        switch event {
        case .rowsPlaced:
            if !rowsPlaced { frames = 0 }
            rowsPlaced = true
            return false
        case .framePresented:
            guard rowsPlaced else { return false }
            frames += 1
            guard frames >= 2 else { return false }
        case .settled:
            guard rowsPlaced, frames >= 1 else { return false }
        case .capPassed:
            break
        }
        holds = false
        rowsPlaced = false
        frames = 0
        return true
    }

    /// The length of the text's way out (seconds): the dissolve, or a cut with Reduce Motion.
    public static func dissolve(reduceMotion: Bool) -> Double { reduceMotion ? 0 : dissolve }
}
