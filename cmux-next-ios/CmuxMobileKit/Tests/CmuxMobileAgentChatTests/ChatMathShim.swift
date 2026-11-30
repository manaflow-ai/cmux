#if os(iOS)
@testable import CmuxMobileMarkdown

/// 13ec63fa's version of `ChatMathShim`: its renderer counts no paint signal, and it has no placement observer.
@MainActor enum ChatMathShim {
    static func paint() -> (answers: Int, seconds: Double)? { nil }
    static func paintSummary() -> String { "paintSignal uncounted" }
    static func need(_ host: WebMarkdownUIView) -> String { "\(host.engine)" }
    /// The settle time the transcript checks use (head's `WebMarkdownPlaces.rest`).
    static var rest: Double { 0.15 }
    static func observer() -> (followed: Int, observing: Bool) { (0, false) }
    static func settleSummary() -> String { "settle n/a" }
}
#endif
