import Foundation

extension DevSwitch {
    /// The open agent chat's older pages read ahead to this phone's disk (CmuxMobileLive
    /// `ChatPagePrefetcher`), so scrolling up reads them without the Mac. "on": while the chat is
    /// idle and nothing else wants the link. "streaming": also while a turn runs, in small pages
    /// (the turn's words then share the channel with them). "off": older pages come from the Mac
    /// as the reader scrolls, as before. Applies to the next page.
    public static let chatPagesAhead = DevSwitch("chat.pagesAhead", title: "Chat Pages Kept Ahead", default: "on", [
        "on": "On (while the chat is idle)", "streaming": "On, also while a turn runs", "off": "Off (read as you scroll)",
    ])
}
