import Foundation

/// A card opened from the grid, as Safari opens one: the tab's frozen card grows to the page, and
/// the live page takes its place once the zoom has landed.
///
/// The page layer used to build the opened tab's live page in the update that started the zoom.
/// The zoom's frames come from the main thread, so nothing moved until the page was built: a tap
/// on a chat's, a terminal's or a web page's card waited 160 to 730 ms before its first frame
/// (simulator, 2026-12-14; the tab already on the grid as the page moved after 50 to 100 ms). Now
/// the card that was on the grid is what zooms, a picture that costs nothing to move, and the page
/// is built behind it at rest, where no frame of motion can be late.
///
/// The tab keeps its card for as long as it has no live page: through a zoom that is turned back
/// to the grid, and on the grid after it, until a zoom to the page lands.
enum LandingPage {
    /// The tab whose card stands for its page after `id`'s card is opened from the settled grid.
    ///
    /// - `active`: the tab whose live page is mounted (the page layer's).
    /// - `landing`: the tab still waiting for its page from an earlier zoom, if any.
    /// - `reduceMotion`: the zoom is a cut, not a flight: the page is built at once, as before.
    static func landing(opening id: String, active: String?, landing: String?, reduceMotion: Bool) -> String? {
        if reduceMotion { return nil }
        // Its page is mounted already (the tab the grid was opened from): it zooms itself.
        if id == active, landing != id { return nil }
        return id
    }

    /// Whether `tab`'s card is drawn in place of its live page.
    static func cardStandsIn(tab: String, landing: String?) -> Bool { tab == landing }
}
