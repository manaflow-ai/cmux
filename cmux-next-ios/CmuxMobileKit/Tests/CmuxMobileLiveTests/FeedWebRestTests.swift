#if os(iOS)
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit

/// In the bound suite (serialized with it: its teardown check counts every Feed the suite made).
extension FeedWebEngineBoundTests {
    /// cmux#72002: a Feed whose rows on screen hold their web views comes to rest. It stops moving, the heights its
    /// bodies drew go in, and every row on screen shows its drawing, not its text. Each attempt is a Feed of bodies
    /// the renderer has not measured: the walk's own rig is measured or not by the order the suite runs in, and in
    /// 4 of 5 CI runs it never came to rest. The timeline names what stood in the way, each time it changed.
    @Test func aFeedOfUnmeasuredBodiesComesToRestWithEveryRowDrawn() async {
        for attempt in 0 ..< 3 {
            await Self.withRig(rows: 48, "rest-\(attempt)", salt: " (\(UUID().uuidString.prefix(8)))") { rig in
                let start = Date()
                var timeline: [String] = []
                var last: String?
                var rested = false
                await Self.wait(seconds: 20, in: rig.window) {
                    let blockers = Self.restBlockers(rig).joined(separator: " ")
                    if blockers != last, timeline.count < 40 {
                        timeline.append(String(format: "t=%.2f ", Date().timeIntervalSince(start)) + (blockers.isEmpty ? "rest" : blockers))
                        last = blockers
                    }
                    rested = blockers.isEmpty
                    return rested
                }
                Self.report("rest-\(attempt)", "rested=\(rested) marks=\(rig.list.movingMarks) "
                    + "heights=[\(rig.list.heightReports.joined(separator: " "))] timeline: \(timeline.joined(separator: " | "))")
                #expect(rested, "attempt \(attempt): the Feed was not at rest within 20 s: \(last ?? "")")
            }
        }
    }
}
#endif
