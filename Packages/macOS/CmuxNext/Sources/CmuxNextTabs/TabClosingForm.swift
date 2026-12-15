import CoreGraphics

/// What a closing tab keeps from the frame its close began in, while its width goes to nothing (`TabCell.closingChanged`).
///
/// Chrome draws a closing tab as an inactive tab at each width of the close: its favicon keeps its place from the tab's
/// left edge, its title stays where it was and is cut where the tab ends, down to a sliver, then the favicon is cut the
/// same way; nothing fades (read frame by frame from Aziz's recording, 2026-12-07: "the animation basically gets rid
/// of the text ... just make sure it's done like chrome"). So a closing tab changes form at no width: it lays out at
/// each one with what it showed when the close began, and its own end cuts what no longer fits.
struct TabClosingForm: Equatable {
    /// The parts it showed (not hovered, not selected: the hover and the selection go in the close's first frame).
    var visibility: TabChromeVisibility
    /// Its title showed. False for a title its marks had left less than its floor (`TabTitleRoom`): it stays hidden.
    var showsTitle: Bool
    /// Its marks had given their room to its title (`TabStripMetrics.crowdedMarks`) and stay out of its way.
    var marksYield: Bool
}

/// What a titled tab does with the room its trailing marks leave its title (`TabCell.layoutParts`).
enum TabTitleRoom {
    /// The title shows in the room it has.
    case shows
    /// The marks give the title their room: the layout runs once more with them out of its way.
    case yields
    /// The title hides: the icon and the marks only.
    case hides

    /// Leo 2026-11-23: "what? you guys still didnt merge stuff for fixing this..." (a 1-2 px sliver of a clipped title
    /// beside the icon). Marks that leave the title less than `floor` (about 3 characters, or the whole of a shorter
    /// title) hide it: the icon alone, never a sliver.
    ///
    /// Leo 2026-11-27: "ok why dont your tabs have any names/letters showing up? that intentional?". A crowded agent
    /// tab's status, machine and presence marks took all of its title room, so the title hid. The marks give way first
    /// (`canYield`: `metrics.crowdedMarks`, by default onto the icon) when that leaves the title its floor (`yieldedRoom`).
    ///
    /// A closing tab is no tab at rest: its own shrinking end cuts its title, and a title that hid as soon as the end
    /// width left it no room hid in the close's first frame. It keeps what `closing` holds at every width.
    static func resolve(closing: TabClosingForm?, visibleWidth: CGFloat, floor: CGFloat, canYield: Bool, yieldedRoom: CGFloat) -> TabTitleRoom {
        if let closing { return closing.showsTitle ? .shows : .hides }
        guard visibleWidth < floor else { return .shows }
        return canYield && yieldedRoom >= floor ? .yields : .hides
    }
}
