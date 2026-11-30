#if os(iOS) && DEBUG
import CmuxMobileMarkdown
import SwiftUI

/// `CMUX_MOBILE_WEB_CENSUS=1` (DEBUG): a 2 pt accessibility element, `feed.webCensus`, whose value is
/// how many web views (each its own WebContent process) and Feed row cells are alive, read twice a
/// second. A UI test reads it after its own accessibility snapshots (FeedWebEngineCensusUITests).
struct FeedWebCensusProbe: View {
    static let isEnabled = ProcessInfo.processInfo.environment["CMUX_MOBILE_WEB_CENSUS"] == "1"

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let text = Self.line()
            Color.clear
                .frame(width: 2, height: 2)
                .accessibilityElement()
                .accessibilityIdentifier("feed.webCensus")
                .accessibilityLabel("web census")
                .accessibilityValue(text)
        }
        .allowsHitTesting(false)
    }

    @MainActor static func line() -> String {
        let census = WebMarkdownRenderer.shared.census
        return "\(census) cells=\(FeedRowCell.alive.load(ordering: .relaxed))"
    }
}
#endif
