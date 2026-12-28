extension AgentPaneNewTab {
    /// Whether `other` draws the same New Tab screen: the two differ at most in the input token (each Cmd-T has its
    /// own), the bar's places (open tabs, workspaces, folders, actions) and the warm chat list, which the page reads only at
    /// its first load. The page
    /// keeps its screen mounted for such an adoption (webviews newtab/adoption.ts `sameNewTabScreen`): SHORTCUT
    /// FRAMES F2, a remount moved the content twice after Cmd-T.
    public func drawsSameScreen(as other: AgentPaneNewTab) -> Bool {
        var (mine, theirs) = (self, other)
        (mine.inputToken, theirs.inputToken, mine.warm, theirs.warm) = (nil, nil, nil, nil)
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

    /// Whether `other` starts in the same folder (`cwd` and `start?.cwd`) as this page: when true,
    /// the folder's trust read has not changed, so an owed frame skips `afterTrustRead` and needs one frame.
    func hasSameFolder(as other: AgentPaneNewTab) -> Bool {
        cwd == other.cwd && start?.cwd == other.start?.cwd
    }

    /// Whether `other` draws the same base screen when a split's inherited chat pick (`startAs`) is ignored:
    /// differs at most in `inputToken`, `warm`, `omnibar`, and `startAs`.
    public func drawsSameBaseScreen(as other: AgentPaneNewTab) -> Bool {
        var (mine, theirs) = (self, other)
        (mine.inputToken, theirs.inputToken, mine.warm, theirs.warm, mine.startAs, theirs.startAs) = (nil, nil, nil, nil, nil, nil)
        mine.omnibar = theirs.omnibar
        return mine == theirs
    }

    /// Whether a picture of `self` can stand in as the interim cover for `other`: true when they differ at
    /// most in `inputToken`, `warm`, `omnibar`, and (when `self` had no `startAs`) `startAs`. A split-width
    /// cover prefetched for a parked spare (`startAs == nil`) covers a Cmd-D split (`startAs != nil`) until
    /// the live page paints its updated chips; a page that already drew a split's `startAs` drops its cover
    /// when `startAs` clears or changes.
    func keepsCoverScreen(for other: AgentPaneNewTab) -> Bool {
        if startAs != nil, startAs != other.startAs { return false }
        return drawsSameBaseScreen(as: other)
    }

    /// What ``drawsSameScreen(as:)`` compares, less what it skips (the input token, the warm chat list, the bar's
    /// places): what a kept picture of this screen is kept with (``AgentPaneNewTabFrame``), so a picture holds no
    /// chat list and no history of the bar.
    var screenKey: AgentPaneNewTab {
        var key = self
        (key.inputToken, key.warm, key.omnibar) = (nil, nil, AgentPaneOmnibar())
        return key
    }
}
