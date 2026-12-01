#if os(iOS)
@testable import CmuxMobileMarkdown

/// What `ChatMathScrollFrameTests` reads from the renderer that a commit may not count (13ec63fa's shim returns nil).
@MainActor enum ChatMathShim {
    /// The paint signal so far: drawings revealed, and its main-thread time (s).
    static func paint() -> (answers: Int, seconds: Double)? {
        let cost = PooledWebView.paintCost
        return (cost.answers, cost.askSeconds + cost.answerSeconds)
    }

    static func paintSummary() -> String {
        let cost = PooledWebView.paintCost
        func ms(_ seconds: Double) -> String { String(format: "%.3f", seconds * 1000) }
        return "paintSignal asks=\(cost.asks) askMs total=\(ms(cost.askSeconds)) max=\(ms(cost.askMax)) "
            + "answers=\(cost.answers) answerMs total=\(ms(cost.answerSeconds)) max=\(ms(cost.answerMax))"
    }
    static func need(_ host: WebMarkdownUIView) -> String { "\(host.demand)" }

    /// How long a list stays still before it reads as at rest (s): the placement observer's (13ec63fa: no observer;
    /// its shim gives the settle time the transcript checks use).
    static var rest: Double { WebMarkdownPlaces.rest }

    /// The placement observer: how many web bodies it follows, and whether it is installed (13ec63fa: none).
    static func observer() -> (followed: Int, observing: Bool) {
        (WebMarkdownPlaces.shared.followed, WebMarkdownPlaces.shared.isObserving)
    }

    /// The placement observer's settle work so far: hosts that waited for their list to rest, the changes made at
    /// rest, and the passes that left some for the next frame.
    static func settleSummary() -> String {
        let cost = WebMarkdownPlaces.shared.cost
        return "settle waitedForRest=\(cost.waitedForRest) changes=\(cost.settleChanges) cuts=\(cost.settleCuts)"
    }
}
#endif
