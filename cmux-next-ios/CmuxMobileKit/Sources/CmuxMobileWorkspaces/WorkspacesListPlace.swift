#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import UIKit

typealias WorkspacesListGeometry = ListPlaceGeometry

/// Where the Workspaces list is among all its rows (`geometry`), and, for an indicator that is
/// not the list's own (`WorkspacesScrollKnob`, `WorkspacesIndicatorProxy`), sending the list to a
/// place among them (`seek`).
///
/// Inside the pages held a place is an offset. Outside them the list is asked for the pages
/// there (`ask`, the way Reveal in List gets its page), and the rows show when they are in
/// (`applied`): until then the rows on screen stay. Nothing is blank at any point: the list never
/// scrolls to where it holds no row.
@MainActor
final class WorkspacesListPlace {
    private weak var list: UICollectionView?

    /// The rows before the pages held, in them and after them, and the pages (nil: every row).
    var rows = (before: 0, held: 0, after: 0)
    var pageWindow: Range<Int>?
    /// The page a row of the whole list is on, and a request for other pages (the list's owner).
    var pageOfRow: ((Int) -> Int)?
    var ask: ((Range<Int>) -> Void)?

    /// Another indicator sends the list to places through this (`app`, `proxy`).
    private(set) var seeks = false
    /// A place whose pages are not held yet: the pages asked for, and since when.
    private var seeking: (place: CGFloat, asked: Range<Int>, since: CFTimeInterval)?
    var isSeeking: Bool { seeking != nil }

    /// Places that needed other pages, and the longest any waited for them, in milliseconds (the
    /// bench).
    private(set) var seekCount = 0
    private(set) var seekLongestMs: Double = 0

    /// Rows kept between the screen and an end of the pages held that is not the list's end: a
    /// place nearer than this gets its own pages.
    static let margin: CGFloat = 30

    func attach(to list: UICollectionView) {
        self.list = list
    }

    /// Whose indicator the list shows, read with each model the list is given: the list's own
    /// (the system's) unless the app's or the proxy's stands in for it.
    func refresh(_ mode: WorkspacesIndicatorMode) {
        guard let list else { return }
        let own = mode == .system || mode == .length
        if list.showsVerticalScrollIndicator != own { list.showsVerticalScrollIndicator = own }
        guard seeks == own else { return }
        seeks = !own
        if !seeks { seeking = nil }
    }

    // MARK: Where the list is

    func geometry() -> WorkspacesListGeometry? {
        guard let list, list.bounds.height > 0 else { return nil }
        let insets = list.adjustedContentInset, safe = list.safeAreaInsets
        var geometry = WorkspacesListGeometry()
        // With no row of a workspace held, the content is all there is to place.
        if rows.held > 0 { (geometry.before, geometry.held, geometry.after) = rows }
        geometry.content = list.contentSize.height
        geometry.visible = list.bounds.height - insets.top - insets.bottom
        // The system indicator's own track: between the bars, less the list's indicator insets (the
        // room for what floats over its bottom, and the connection banner's over its top).
        geometry.track = list.bounds.height - safe.top - safe.bottom - list.verticalScrollIndicatorInsets.top - list.verticalScrollIndicatorInsets.bottom
        geometry.scrolled = list.contentOffset.y + insets.top
        return geometry
    }

    /// A finger began to scroll the list itself: a place still waiting for its pages is dropped.
    func listDragged() {
        seeking = nil
    }

    // MARK: Going to a place

    /// Shows the list at `place` of the whole list (0 its top, 1 its end). Inside the pages held,
    /// at once. Outside them the pages there are asked for, and the list goes there when they
    /// are in (`applied`); the rows on screen stay until then.
    func seek(_ place: CGFloat) {
        guard seeks, let geometry = geometry(), geometry.scrolls else { return }
        let place = min(max(place, 0), 1)
        let top = geometry.rowAtTop(place)
        let screen = geometry.row > 0 ? geometry.visible / geometry.row : 0
        // The rows held reach `margin` past the screen there, or end where the list does.
        let lower = CGFloat(geometry.before) + (geometry.before > 0 ? Self.margin : 0)
        let upper = CGFloat(geometry.before + geometry.held) - (geometry.after > 0 ? Self.margin : 0)
        guard let pageWindow, let ask, top < lower - 0.5 || top + screen > upper + 0.5 else { return land(place, geometry) }
        let page = max(0, pageOfRow?(Int(top)) ?? Int(top) / WorkspacesListPages.size)
        let wanted = max(0, page - 1)..<(page + 2)
        // These are the pages already: the rows are as near as the list has them.
        guard wanted != pageWindow else { return land(place, geometry) }
        let now = CACurrentMediaTime()
        if seeking == nil { seekCount += 1 }
        let since = seeking?.since ?? now
        let asked = seeking?.asked
        seeking = (place, wanted, since)
        if asked != wanted { ask(wanted) }
    }

    /// The list applied rows: a place that waited for its pages shows now, or asks again when
    /// the pages that came are not the ones it needs (the finger moved on).
    func applied() {
        guard let waiting = seeking else { return }
        list?.layoutIfNeeded()
        seek(waiting.place)
    }

    private func land(_ place: CGFloat, _ geometry: WorkspacesListGeometry) {
        guard let list else { return }
        if let waiting = seeking {
            seeking = nil
            let ms = (CACurrentMediaTime() - waiting.since) * 1000
            seekLongestMs = max(seekLongestMs, ms)
            #if DEBUG
            ListApplyProbe.shared.onSeek?("workspaces", ms)
            #endif
        }
        let lowest = -list.adjustedContentInset.top
        let highest = max(lowest, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
        let y = min(max(geometry.scrolled(at: place) + lowest, lowest), highest)
        // A plain offset: no scroll animation, and no end callbacks of one.
        if abs(y - list.contentOffset.y) > 0.25 { list.contentOffset.y = y }
    }
}
#endif
