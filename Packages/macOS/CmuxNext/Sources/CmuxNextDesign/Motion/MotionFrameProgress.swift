#if DEBUG || CMUX_BENCH_HOOKS
/// How a `debug.new_tab {action: "frame_strip"}` recording moved outside the content and the
/// tab strip (motion proofs, scripts/cmux-next/motion-proof.py, hq-1d). Each frame's `progress`
/// (0 = before, 1 = final, from its pixel shares) never goes back (`reversals`) or leaps (`jumps`
/// over `jump`, default 0.6; `maxStep`). The proof's other knobs: `gesture: "plus"` presses the
/// focused strip's + (its intent) instead of a key, `gesture: "drag_new"` drags the strip's first
/// tab while a CLI new tab lands, `content: "none"` (splits) takes no content area. Tab motion is
/// judged from the strip's own `tabs.travel` samples while `debug.motion` records
/// (``MotionTravelSummary``): a sliding cell is not monotonic in pixels.
public nonisolated struct MotionFrameProgress: Sendable, Equatable, Encodable {
    private let jump: Double?
    /// `[outsideBefore, outsideFinal]` per frame, judged by `motion.path.frameProgress` in cmux-design-core.
    private var frames: [[Double]] = []
    private var moving = 0
    private var tabs: MotionTravelSummary?

    public init(jump: Double?) {
        self.jump = jump
    }

    /// One frame, from its pixel shares outside the content and the strip that match the frame
    /// before the gesture and the final frame.
    public mutating func add(outsideBefore: Double, outsideFinal: Double) {
        frames.append([outsideBefore, outsideFinal])
    }

    /// The report fields: `moving` (frames between before and final), `reversals`, `jumps`,
    /// `max_step`, and the strip's `tabs_moving_frames`, `tabs_restarts` (a second motion in one
    /// gesture) and `tabs_peak_travel`.
    public func fields(moving: Int, tabs: MotionTravelSummary) -> [String: Double] {
        var request = self
        (request.moving, request.tabs) = (moving, tabs)
        return DesignCore.value("motion.path.frameProgress", request, as: [String: [String: Double]].self, else: [:])["fields"] ?? [:]
    }
}
#endif
