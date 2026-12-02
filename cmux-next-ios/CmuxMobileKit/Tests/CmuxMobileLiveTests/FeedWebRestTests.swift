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
    /// the renderer has not measured, timed from its rows' first layout (the rig does not wait for the rest), in the
    /// same process as every other suite, as the walk test is. The timeline names what stood in the way each time it
    /// changed.
    @Test func aFeedOfUnmeasuredBodiesComesToRestWithEveryRowDrawn() async {
        for attempt in 0 ..< 3 {
            await Self.withRig(rows: 48, "rest-\(attempt)", salt: " (\(UUID().uuidString.prefix(8)))", waitsForRest: false) { rig in
                let rest = await Self.restingWithRowsShown(rig, seconds: 30)
                Self.report("rest-\(attempt)", "rest=\(rest.line) \(rest.load) marks=\(rig.list.movingMarks) "
                    + "heights=[\(rig.list.heightReports.joined(separator: " "))] timeline: \(rest.timeline.joined(separator: " | "))")
                #expect(rest.rested, "attempt \(attempt): the Feed was not at rest within 30 s: \(rest.why)")
            }
        }
    }
}
#endif
