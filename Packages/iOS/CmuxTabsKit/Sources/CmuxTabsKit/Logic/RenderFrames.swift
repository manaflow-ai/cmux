import Foundation

/// A zoom's frames as the display showed them while it ran on the render server (`PageStage`):
/// the display's vsyncs from the commit that carried the flight to its settle
/// (`RenderFrameClock`), measured off the main thread. The first moving frame is the first one
/// shown after the commit; a missed frame is an interval longer than 1.5 nominal frames between
/// two of the flight's frames (a vsync the display did not tick at its rate).
///
/// What this cannot see is a frame the render server itself dropped: that shows only in a screen
/// recording (`tab_zoom_video_frames.py` reads one's frame times).
struct RenderFrames: Equatable, Sendable {
    struct Vsync: Equatable, Sendable {
        var vsync: Double
        var target: Double
    }

    var frames = 0
    var missed = 0
    var missedWorstMs = 0.0
    var worstMs = 0.0
    var over16 = 0
    var over8 = 0
    var inputMs = 0.0
    var retargetMs = 0.0
    var nominalMs = 0.0
    var firstMs: [Double] = []

    /// - Parameters:
    ///   - committed: media time the flight's commit reached the render server.
    ///   - input: the touch (or the call) that started it.
    ///   - settled: when it settled.
    ///   - retargets: the inputs that turned it mid-flight (each sent at once).
    init(vsyncs: [Vsync], committed: Double, input: Double, settled: Double, retargets: [Double] = []) {
        let nominal = vsyncs.map { $0.target - $0.vsync }.filter { $0 > 0.001 }.min() ?? (1.0 / 60)
        nominalMs = (nominal * 10000).rounded() / 10
        // Frames shown after the commit (a frame whose vsync is past it), up to the settle.
        let shown = vsyncs.map(\.target).filter { $0 > committed && $0 <= settled + nominal }
        guard let first = shown.first else { return }
        frames = shown.count
        inputMs = ((first - input) * 10000).rounded() / 10
        var intervals: [Double] = []
        for i in 1..<max(1, shown.count) { intervals.append(shown[i] - shown[i - 1]) }
        let limit = nominal * ZoomFrameLog.missFactor
        let misses = intervals.filter { $0 > limit }
        missed = misses.count
        missedWorstMs = ((misses.max() ?? 0) * 10000).rounded() / 10
        worstMs = ((intervals.max() ?? 0) * 10000).rounded() / 10
        over16 = intervals.filter { $0 > 1.0 / 60 + ZoomFrameLog.jitter }.count
        over8 = intervals.filter { $0 > 1.0 / 120 + ZoomFrameLog.jitter }.count
        firstMs = intervals.prefix(ZoomFrameLog.leading).map { ($0 * 10000).rounded() / 10 }
        var worstTurn = 0.0
        for r in retargets {
            if let next = shown.first(where: { $0 > r }) { worstTurn = max(worstTurn, next - r) }
        }
        retargetMs = (worstTurn * 10000).rounded() / 10
    }
}
