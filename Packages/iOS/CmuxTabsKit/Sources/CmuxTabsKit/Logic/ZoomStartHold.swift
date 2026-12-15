/// When a zoom that starts from rest begins to move (`TabZoomDriver`). Its first display frame
/// holds still: that frame renders the change that started the zoom (the grid, the zoom rect, a
/// tapped card's page). Each next frame that comes late holds still too, up to `maxHold`: a
/// tapped card's page can take more than one frame to build, and a curve stepped through those
/// frames moved at half rate (a step, then a still frame) before it ran smoothly (T29, Aziz
/// 2026-12-05: "a slight hitch in pane grid when zooming in"). Held, the zoom starts a few
/// frames later and its first steps land on frames at the display's rate: one motion.
struct ZoomStartHold: Equatable, Sendable {
    /// The longest the zoom waits for an on-time frame after its build frame (seconds): past it
    /// the zoom moves anyway, so a page that never settles cannot keep the tap from answering.
    static let maxHold = 0.1
    /// A frame is late past this many display frames.
    static let lateFactor = 1.5

    private(set) var frames = 0
    private(set) var held = 0.0

    /// Whether this display frame holds still: `interval` since the previous frame, `frame` the
    /// display's frame duration.
    mutating func holds(interval: Double, frame: Double) -> Bool {
        defer { frames += 1 }
        if frames == 0 { return true }
        held += interval
        guard held < Self.maxHold else { return false }
        return interval > frame * Self.lateFactor
    }
}
