import Foundation

extension DevSwitch {
    /// The open agent chat's older pages read ahead to this phone's disk (CmuxMobileLive
    /// `ChatPagePrefetcher`), so scrolling up reads them without the Mac. "on": while nothing else
    /// wants the link. "off": no page is read ahead; older pages come as the reader scrolls (off
    /// this phone's disk when an earlier run kept them, else from the Mac). Applies to the next page.
    public static let chatPagesAhead = DevSwitch("chat.pagesAhead", title: "Chat Pages Kept Ahead", default: "on", [
        "on": "On", "off": "Off (read as you scroll)",
    ])
}
