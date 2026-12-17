#if os(iOS) && DEBUG
import CmuxMobileMarkdown
import SwiftUI

/// `CMUX_MOBILE_WEB_CENSUS=1` (DEBUG): a 2 pt accessibility element, `feed.webCensus`, whose value is
/// how many web views (each its own WebContent process) and Feed row cells are alive, read twice a
/// second, each reading numbered (`tick=`). A UI test reads it after its own accessibility snapshots
/// (FeedWebEngineCensusUITests).
struct FeedWebCensusProbe: View {
    static let isEnabled = ProcessInfo.processInfo.environment["CMUX_MOBILE_WEB_CENSUS"] == "1"

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let text = Self.line()
            Color.clear
                .frame(width: 2, height: 2)
                .accessibilityElement()
                .accessibilityIdentifier("feed.webCensus")
                .accessibilityLabel(Text(verbatim: "web census"))
                .accessibilityValue(text)
        }
        .allowsHitTesting(false)
    }

    /// Readings so far: a test waits for the next one (`tick=`) instead of for a time.
    @MainActor private static var ticks = 0

    @MainActor static func line() -> String {
        ticks += 1
        return "tick=\(ticks) \(WebMarkdownRenderer.censusLine()) cells=\(FeedRowCell.alive.load(ordering: .relaxed))"
    }
}
#endif
