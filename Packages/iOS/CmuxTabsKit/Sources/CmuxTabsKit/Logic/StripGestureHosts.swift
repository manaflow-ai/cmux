import Foundation

/// What a quick slide is doing (`QuickSlideState.phase`), shared by the strip, whose gestures
/// start the scrub, the drop, the fling and the dock, and the layer over the page, which draws them.
enum QuickSlidePhase: Equatable, Sendable, CaseIterable {
    case idle
    /// The finger is on the edge rail.
    case railing
    /// The strip was held and turned into a scrubber.
    case scrubbing
    /// The strip was pulled down: the drawer follows the finger.
    case dropping
    /// The drawer stays open for taps (a short pull lifted on no tile).
    case dropOpen
    /// The strip is being dragged or thrown in `fling` mode.
    case flinging
    /// The strip was held and opened into the fisheye dock (`dock`).
    case docking
    /// The dock let go on an entry: its preview grows into the page (`landingTarget`).
    case landing

    /// The view whose handlers end this phase (nil: nothing to end). The strip's gestures end the
    /// phases they start, by their lift or by their cancel when the system takes the touch; the
    /// layer ends the rail, the drawer left open for taps, and the dock's landing.
    var endedBy: StripGestureView? {
        switch self {
        case .idle: nil
        case .scrubbing, .dropping, .flinging, .docking: .strip
        case .railing, .dropOpen, .landing: .quickSlideLayer
        }
    }
}

/// The views on the tabs screen whose handlers end a strip gesture.
enum StripGestureView: Equatable, Sendable {
    /// `PagedTabStrip`, in the toolbar: its drag, its hold, and their cancels.
    case strip
    /// `QuickSlideLayer`, over the page: the rail, the drawer and the dock's landing.
    case quickSlideLayer
}

/// Whether the views that end a strip gesture are mounted, and what a gesture whose view left
/// before it ended has stranded.
///
/// A gesture's flag outlives its view: the tabs screen holds `ChromeState.swiping` and the quick
/// slide's phase, and only the strip and the layer end them, from their own handlers. A view that
/// leaves mid-gesture runs none of them (the grid opened by a second finger on Tabs or a pinch
/// while one finger holds the strip; the address field taking the bar). The flag then stayed set:
/// a strip swipe kept every page from taking input, and a dock left open covered every terminal,
/// so no page claimed the Mac's terminal size until the strip was touched again. The tabs screen
/// ends what `stranded` names, the one place that outlives both views.
struct StripGestureHosts: Equatable, Sendable {
    /// The strip is mounted, with its gestures' handlers.
    var strip: Bool
    /// The quick slide's layer is mounted.
    var quickSlideLayer: Bool

    init(strip: Bool, quickSlideLayer: Bool) {
        self.strip = strip
        self.quickSlideLayer = quickSlideLayer
    }

    /// Where the tabs screen mounts them. The strip is in the toolbar, which stays through a zoom
    /// and leaves only on the settled grid, and it gives way to the address field. The layer is
    /// over the settled page only, while the theme turns a quick slide on.
    init(zoom: TabZoomState.Phase, showsStrip: Bool, quickSlide: Bool, editing: Bool) {
        strip = showsStrip && zoom != .overview && !editing
        quickSlideLayer = showsStrip && quickSlide && zoom == .page && !editing
    }

    func hosts(_ view: StripGestureView) -> Bool {
        switch view {
        case .strip: strip
        case .quickSlideLayer: quickSlideLayer
        }
    }

    /// What has lost the view that would end it: the quick slide in `phase`, and a strip drag
    /// that is moving the page (`stripDragging`).
    func stranded(quickSlide phase: QuickSlidePhase, stripDragging: Bool) -> Stranded {
        Stranded(quickSlide: phase.endedBy.map { !hosts($0) } ?? false, stripDrag: stripDragging && !strip)
    }

    /// A strip gesture whose view left before it ended.
    struct Stranded: Equatable, Sendable {
        /// The quick slide is open with no view left to end it: it closes where it is.
        var quickSlide = false
        /// The strip's finger was moving the page and the strip is gone: its release never comes.
        var stripDrag = false

        var any: Bool { quickSlide || stripDrag }
    }
}

/// The entry a strip release lands on.
enum StripRelease {
    /// `requested` while the screen's entries still have it; else the active tab, as a cancelled
    /// drag goes back to it. The strip's index can trail the screen's entries by a render (a tab
    /// the Mac closed as the finger lifted). Nil: no entry to land on, so the swipe ends where it
    /// is.
    static func entry(_ requested: Int, count: Int, active: Int?) -> Int? {
        let entries = 0..<count
        if entries.contains(requested) { return requested }
        return active.flatMap { entries.contains($0) ? $0 : nil }
    }
}
