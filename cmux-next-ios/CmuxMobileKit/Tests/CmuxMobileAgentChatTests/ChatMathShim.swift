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
}
#endif
