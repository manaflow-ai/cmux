import Foundation

/// A card opened from the grid, as Safari opens one: the tab's frozen card grows to the page, and
/// the live page takes its place once the zoom has landed.
///
/// The page layer used to swap live pages in the update that started the zoom: the page of the
/// tab the grid was opened from was taken down and the opened tab's was built. The zoom's frames
/// come from the main thread, so nothing moved until that was done: a tap on a chat's, a
/// terminal's or a web page's card waited 160 to 730 ms before its first frame (simulator,
/// 2026-12-14; a zoom of the tab already on screen moved after 40 to 70 ms). Now the card that was
/// on the grid is what zooms, a picture that costs nothing to move, and the swap happens at rest
/// behind it, where no frame of motion can be late.
///
/// Until a zoom to the page lands, the opened tab keeps its card and the page that was mounted
/// stays mounted, unseen: through a zoom that is turned back to the grid, and on the grid after
/// it.
struct LandingPage: Equatable, Sendable {
    /// The card's fade over the live page that takes its place (seconds). Safari dissolves a
    /// tab's snapshot into its page in 80 to 100 ms (iOS 27.2 simulator, 2026-12-14).
    static let fade = 0.09

    /// The page's bottom rows' animation when the phase changes (seconds, nil: none). They fade in
    /// as a zoom lands on the page (`onPage`), and go in the update that leaves it: an animated
    /// removal kept every row up for the fade, at the place a strip neighbour's row moves to
    /// once the page stops being the row of live pages (bench recording, S pinch, 2026-12-21: the
    /// next chat's composer slid across the bottom of the terminal's page for two frames).
    static func rowFade(onPage: Bool) -> Double? { onPage ? fade : nil }

    /// The tab whose card is drawn in place of its live page.
    private(set) var landing: String?
    /// The tab whose live page stays mounted, unseen, until the zoom lands: the one the grid was
    /// opened from.
    private(set) var departing: String?

    /// `id`'s card is opened from the settled grid, before the tab becomes the active one.
    ///
    /// - `active`: the active tab as the card is opened.
    /// - `reduceMotion`: the zoom is a fade, not a flight: the pages swap at once, as before.
    mutating func open(_ id: String, active: String?, reduceMotion: Bool) {
        if reduceMotion {
            self = LandingPage()
            return
        }
        // Its page is mounted (the tab the grid was opened from, or the one kept from a zoom that
        // was turned back): the page zooms itself and nothing waits.
        if id == departing || (id == active && landing != id) {
            self = LandingPage()
            return
        }
        // The page to keep: the one already kept, else the active tab's unless it never got one.
        if departing == nil, let active, active != landing { departing = active }
        landing = id
    }

    /// A zoom settled on the page: the live page is built and the kept one goes.
    mutating func landed() { self = LandingPage() }

    /// The active tab changed. One that was not opened by `open` (a new tab, a closed tab's
    /// neighbour, a link) gets its page the usual way.
    mutating func activeChanged(to active: String?) {
        if landing != active { self = LandingPage() }
    }

    /// Whether `tab`'s card is drawn in place of its live page.
    func cardStandsIn(for tab: String) -> Bool { tab == landing }

    /// Whether `tab`'s live page is mounted without being shown.
    func keepsUnseen(_ tab: String, active: String?) -> Bool { tab == departing && tab != active }
}
