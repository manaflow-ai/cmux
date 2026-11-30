#if os(iOS)
@testable import CmuxMobileMarkdown

/// 13ec63fa's version of `ChatMathShim`: its renderer counts no paint signal.
@MainActor enum ChatMathShim {
    static func paint() -> (answers: Int, seconds: Double)? { nil }
    static func paintSummary() -> String { "paintSignal uncounted" }
    static func need(_ host: WebMarkdownUIView) -> String { "\(host.engine)" }
}
#endif
