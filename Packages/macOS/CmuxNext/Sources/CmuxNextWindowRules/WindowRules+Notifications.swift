/// The notifications ops' methods and types are generated from cmux-tui/spec/window-rules-ops.json
/// (WindowRulesFrontPlugin); these shape their arguments.
extension WindowRules {
    /// What `verb` does with the unread tabs, given each one's notification time (tree order).
    public func unreadPlan(_ verb: UnreadVerb, createdAt: [UInt64?]) -> UnreadPlan? {
        unreadPlan(verb, unread: createdAt.map(UnreadTab.init))
    }

    /// The tab whose agent was prompted last, of `tabs` in tree order (a tie goes to the first in the
    /// tree: `last_prompt` breaks ties by the order it is sent); nil when none was prompted.
    public func lastPrompted<Tab>(_ tabs: [Tab], prompt: (Tab) -> UInt64?) -> Tab? {
        let prompted = tabs.compactMap { tab in prompt(tab).map { (tab, $0) } }
        guard let index = lastPrompt(prompted.map(\.1)), prompted.indices.contains(index) else { return nil }
        return prompted[index].0
    }
}
