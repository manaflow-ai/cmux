#if os(iOS)
@testable import CmuxMobileFeed
import QuartzCore

// Proof only (feed15-r14-noprod-proof, never on a PR): #66553's list with FEED-15's suites and none of
// its product change. FeedApplyCostTests reads FEED-15's cost seams; here they do nothing.
extension FeedListController {
    var laysOutRowsAboveScreen: Bool { get { false } set {} }
    var applyCPU: Double { 0 }
    var layoutInApplyCPU: Double { 0 }
    var layoutCPU: Double { 0 }
    var layoutPasses: Int { 0 }
    var lastCommitAt: CFTimeInterval { CACurrentMediaTime() }
}
#endif
