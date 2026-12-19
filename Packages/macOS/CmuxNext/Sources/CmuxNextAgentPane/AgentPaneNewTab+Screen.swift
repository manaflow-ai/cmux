extension AgentPaneNewTab {
    /// Whether `other` draws the same New Tab screen: the two differ at most in the input token (each Cmd-T has its
    /// own), the bar's places (open tabs, workspaces, folders, actions) and the warm chat list, which the page reads only at
    /// its first load. The page
    /// keeps its screen mounted for such an adoption (webviews newtab/adoption.ts `sameNewTabScreen`): SHORTCUT
    /// FRAMES F2, a remount moved the content twice after Cmd-T.
    public func drawsSameScreen(as other: AgentPaneNewTab) -> Bool {
        var (mine, theirs) = (self, other)
        (mine.inputToken, theirs.inputToken, mine.warm, theirs.warm, mine.parked, theirs.parked) = (nil, nil, nil, nil, nil, nil)
        mine.omnibar = theirs.omnibar
        return mine == theirs
    }

    /// Whether a page that drew `then` when its picture was asked for still draws that screen at `now`, when the
    /// picture is there: the same New Tab screen, or no New Tab page both times. A parked spare is given another
    /// folder's context while its picture is taken (NewTabSparePool's prepare): that picture is of neither screen.
    static func stillDraws(_ then: AgentPaneNewTab?, _ now: AgentPaneNewTab?) -> Bool {
        guard let then, let now else { return then == nil && now == nil }
        return then.drawsSameScreen(as: now)
    }

    /// What ``drawsSameScreen(as:)`` compares, less what it skips (the input token, the warm chat list, the bar's
    /// places): what a kept picture of this screen is kept with (``AgentPaneNewTabFrame``), so a picture holds no
    /// chat list and no history of the bar.
    var screenKey: AgentPaneNewTab {
        var key = self
        (key.inputToken, key.warm, key.parked, key.omnibar) = (nil, nil, nil, AgentPaneOmnibar())
        return key
    }
}
