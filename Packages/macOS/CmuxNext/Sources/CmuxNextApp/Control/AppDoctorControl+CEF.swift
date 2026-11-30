import CmuxNextBrowser
import CmuxNextControl

/// The Chromium host's caches `app.doctor` reports (``CEFTrackerStats``, since launch): a page's clip shape,
/// answered from the last shape when its inputs had not changed, and its occlusion geometry. A miss is a build.
extension AppDoctorControl.Cache {
    static func cef(_ stats: CEFTrackerStats) -> [AppDoctorControl.Cache] {
        [
            .init(name: "cef.clip", hits: stats.clipHits, misses: stats.clipBuilds),
            .init(name: "cef.occlusion", hits: stats.occlusionHits, misses: stats.occlusionBuilds),
        ]
    }
}
