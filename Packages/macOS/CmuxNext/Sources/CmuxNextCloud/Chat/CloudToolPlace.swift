/// Where a Cloud v2 chat's new machine terminal or machine browser lands on this Mac. The chat's page opens every
/// one of them (`cloudTool:`, AgentPaneView+CloudTools.swift) and knows only the chat, so the App keeps the place
/// the person's key or click named until the page's `tab.open` arrives.
///
/// From the chat itself the tool opens beside the chat, as its header's Terminal and Browser do. From a machine
/// terminal or machine browser that chat opened, it opens where a terminal or browser of this Mac would: a new tab in
/// that tab's pane (Ctrl-`, Cmd-Shift-L, a New Tab page pick), or a split of that pane (Cmd-D, Cmd-Shift-D, Split
/// Browser), as a Cloud machine's remote terminal does (``CloudChatFocus/cloudTab(machine:)``).
public nonisolated enum CloudToolPlace: Equatable, Sendable {
    /// Beside the chat: the pane on its right that holds that kind, else a split there (the header's own place).
    case besideChat
    /// A new tab in the pane the open came from.
    case tab
    /// A split of the pane the open came from: below it (`down`), else on its right.
    case split(down: Bool)

    /// `fromChat`: the open came from the chat's own tab, not from a machine tab it opened. `splitDown`: the open is
    /// a split, down or right; nil for a new tab.
    public static func resolve(fromChat: Bool, splitDown: Bool?) -> Self {
        if fromChat { return .besideChat }
        return splitDown.map { .split(down: $0) } ?? .tab
    }

    /// The split's direction, down or right; nil for a place that splits nothing.
    public var splitsDown: Bool? {
        if case .split(let down) = self { return down }
        return nil
    }
}
