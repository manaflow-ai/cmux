#if os(iOS)
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
import UIKit

/// 13ec63fa's version of the bound suite's shim: its hosts take `engine` (.none, .keep, .attach) instead of a
/// demand; it has no waiting hosts, no held heights, no settle batches and no drawn height.
extension FeedWebEngineBoundTests {
    enum Need: Int, Comparable {
        case none, kept, near, visible
        static func < (a: Need, b: Need) -> Bool { a.rawValue < b.rawValue }
    }

    static func setNeed(_ host: WebMarkdownUIView, _ need: Need) {
        host.engine = need == .none ? .none : need == .kept ? .keep : .attach
    }

    static func needName(_ host: WebMarkdownUIView) -> String { "\(host.engine)" }

    /// 13ec63fa keeps no ready web views to let go.
    static func dropReadyWebViews() {}

    static var waitingCount: Int { 0 }

    static func heldHeights(_ list: FeedListController) -> Int { 0 }

    static func settleBatches(_ list: FeedListController) -> Int? { nil }

    static func drawnHeight(_ host: WebMarkdownUIView) -> CGFloat? { nil }
    static func paintSignal() -> (answers: Int, seconds: Double)? { nil }
}
#endif
