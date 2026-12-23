import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// How tall each tab's bottom stack (its composer, its asks) last was, kept across launches: a chat opens over the stack it
/// was closed with, so its last row is where it was before its page says where the stack is now (verify on 26550e7: a guess
/// 20 px too tall drew every chat 20 px high for the first second of a launch).
struct AgentPaneMetalStackHeights {
    static let key = "agentPane.metalTranscript.stackHeights"
    /// The newest height, any tab's: what a tab not seen yet starts from.
    private static let newest = ""
    private static let most = 200
    /// The page's composer card and its quiet row, with nothing typed.
    static let guess: CGFloat = 88

    var defaults = UserDefaults.standard

    private var heights: [String: Double] { defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:] }

    func height(tab: String?) -> CGFloat {
        let heights = heights
        return (tab.flatMap { heights[$0] } ?? heights[Self.newest]).map { CGFloat($0) } ?? Self.guess
    }

    func remember(_ height: CGFloat, tab: String?) {
        var heights = heights
        let height = Double(height)
        guard heights[Self.newest] != height || tab.map({ heights[$0] != height }) == true else { return }
        if heights.count > Self.most { heights = [:] }
        heights[Self.newest] = height
        if let tab { heights[tab] = height }
        defaults.set(heights, forKey: Self.key)
    }
}
#endif
