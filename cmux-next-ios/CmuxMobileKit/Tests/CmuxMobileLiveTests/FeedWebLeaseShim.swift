#if os(iOS)
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
import UIKit

/// How the bound suite reads and drives the renderer's lending: one file, so the same tests run against the commit
/// before the lease owner (its own version of this file) to show their reds there.
extension FeedWebEngineBoundTests {
    /// How much a host needs a web view (`WebMarkdownRenderer.Demand`).
    enum Need: Int, Comparable {
        case none, kept, near, visible
        static func < (a: Need, b: Need) -> Bool { a.rawValue < b.rawValue }
    }

    static func setNeed(_ host: WebMarkdownUIView, _ need: Need) {
        host.demand = WebMarkdownRenderer.Demand(rawValue: need.rawValue) ?? .none
    }

    static func needName(_ host: WebMarkdownUIView) -> String { "\(host.demand)" }

    /// Every ready web view the renderer keeps is let go (and any a host with no demand still holds).
    static func dropReadyWebViews() { renderer.trim() }

    /// Hosts waiting for a web view.
    static var waitingCount: Int { renderer.census.waiting }

    /// Measured heights the list holds for its next settle.
    static func heldHeights(_ list: FeedListController) -> Int { list.heldHeightCount }

    /// Settle batches the list has applied (nil: it has none).
    static func settleBatches(_ list: FeedListController) -> Int? { list.heldBatches }

    /// The height the host's web view drew its body at.
    static func drawnHeight(_ host: WebMarkdownUIView) -> CGFloat? { host.drawnBodyHeight }
    /// The paint signal so far: drawings revealed, and its main-thread time (s).
    static func paintSignal() -> (answers: Int, seconds: Double)? {
        let cost = PooledWebView.paintCost
        return (cost.answers, cost.askSeconds + cost.answerSeconds)
    }
}
#endif
