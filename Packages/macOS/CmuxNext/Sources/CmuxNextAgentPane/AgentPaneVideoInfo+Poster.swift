import Foundation

nonisolated extension AgentPaneVideoInfo {
    /// The baseline longest side of the poster (2x Retina for ~360-384pt chat bubble tiles).
    static let posterSide = 768
    /// Minimum pixel target for the shorter side on ultra-wide/tall clips (e.g. 2010x134 tab strip
    /// recordings), capped by `posterMaxSide` and never upscaled past the source video's native size.
    static let posterMinShortSide = 160
    static let posterMaxSide = 2048

    /// Target longest-side pixel bound for a video poster of `width` x `height`.
    static func posterTargetSide(width: Int, height: Int) -> Int {
        guard width > 0, height > 0 else { return posterSide }
        let long = max(width, height)
        let short = min(width, height)
        let forShortSide = Int((Double(posterMinShortSide) * Double(long) / Double(short)).rounded())
        return min(long, min(posterMaxSide, max(posterSide, forShortSide)))
    }
}
