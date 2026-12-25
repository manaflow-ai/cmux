@testable import CmuxNextBrowser
import Testing

/// `debug.cef` `tracker` is built from `CEFTrackerStats.reportFields` (moved out of the App's `DebugCEF`, #34252): the
/// keys pane-perf-terminal.py reads stay, each with its counter, and the times are milliseconds. The detached-hosting
/// counters (`detaches`, `attaches`, #36541) and the window frame sync fence counters (#44537) are in the report too,
/// as are the fence join and reply times (#61966, #68314), the page commit wait counters (#65987) and the in-tree page
/// counters (#47146): every key the report has is here, so a new counter lands with its row.
@Suite struct CEFTrackerStatsReportTests {
    @Test func everyTrackerKeyReportsItsCounterAndTimesInMilliseconds() {
        var stats = CEFTrackerStats()
        stats.clipReads = 1
        stats.occlusionReads = 2
        stats.clipBuilds = 3
        stats.clipHits = 4
        stats.clipSeconds = 0.125
        stats.geometryPosts = 6
        stats.hostedPages = 7
        stats.hostingRefused = 8
        stats.geometrySkips = 9
        stats.detaches = 10
        stats.attaches = 11
        stats.resizeFences = 12
        stats.resizeFenceJoined = 13
        stats.resizeFencePresented = 14
        stats.resizeFenceMissed = 15
        stats.resizeFencesExpired = 16
        stats.detachSeconds = 0.25
        stats.attachSeconds = 0.5
        stats.resizeFenceJoinSeconds = 0.0625
        stats.resizeFenceReplySeconds = 0.1875
        stats.resizeFenceRepliesLate = 19
        stats.commitWaitsAnswered = 20
        stats.commitWaitsAtBound = 21
        stats.commitWaitsLeft = 22
        stats.commitAnswersLate = 23
        stats.commitAnswersFailed = 24
        stats.commitAnswerSeconds = 0.375
        stats.inTreeAttaches = 26
        stats.inTreeRefused = 27
        stats.inTreeGeometrySkips = 28
        #expect(stats.reportFields == [
            "clip_reads": 1, "occlusion_reads": 2, "clip_builds": 3, "clip_hits": 4, "clip_ms": 125,
            "geometry_posts": 6, "hosted_pages": 7, "hosting_refused": 8, "geometry_skips": 9,
            "detaches": 10, "attaches": 11, "detach_ms": 250, "attach_ms": 500,
            "fences": 12, "fence_joined": 13, "fence_presented": 14, "fence_missed": 15, "fences_expired": 16,
            "fence_join_ms": 62.5, "fence_reply_ms": 187.5, "fence_reply_late": 19,
            "commit_answered": 20, "commit_at_bound": 21, "commit_left": 22, "commit_answer_late": 23,
            "commit_answer_failed": 24, "commit_answer_ms": 375,
            "in_tree_attaches": 26, "in_tree_refused": 27, "in_tree_geometry_skips": 28,
        ])
    }

    /// The drag work line carries the detach, attach and fence join times as integer microseconds, so its press-to-release
    /// delta is that drag's time (goal instant-splits: the s9 first frame with 9 detaches).
    @MainActor @Test func dragWorkCountsCarryDetachAttachAndFenceJoinMicroseconds() {
        let saved = CEFHostView.trackerStats
        defer { CEFHostView.trackerStats = saved }
        CEFHostView.trackerStats = CEFTrackerStats()
        CEFHostView.trackerStats.detachSeconds = 0.0123
        CEFHostView.trackerStats.attachSeconds = 0.004
        CEFHostView.trackerStats.resizeFenceJoinSeconds = 0.0005
        let counts = Dictionary(CEFEngine.dragWorkCounts, uniquingKeysWith: { first, _ in first })
        #expect(counts["detach_us"] == 12_300)
        #expect(counts["attach_us"] == 4_000)
        #expect(counts["fence_join_us"] == 500)
        #expect(counts["detaches"] == 0)
    }
}
