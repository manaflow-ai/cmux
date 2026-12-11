/// How often one chat page was pictured, by who asked, and which thread drew each picture (`debug.agent_pane pacer`'s
/// `pictures`).
///
/// A page's picture is a bitmap of the whole page (2,880 by 1,800 pixels in a full window on a 15-inch display).
/// Decoding the engine's JPEG and copying it into that bitmap took 50 to 170 ms each time on the main thread: 24 of
/// 128 stalls, 2.0 s, in two minutes of opening chats (2026-12-07). `drawnOnMain` counts the pictures the main thread
/// drew, and stays 0.
public nonisolated struct PagePictureCounts: Equatable, Sendable {
    /// Who asks for a page's picture (``AgentPaneView/pageImage(for:)``).
    public nonisolated enum Use: String, Sendable, CaseIterable {
        /// The last frame, which a later document's cover shows (``AgentPaneView/rememberLastFrame(fresh:done:)``):
        /// a moment after a paint report or the person's click or key, at most one in five seconds.
        case cover
        /// The next launch's first frame, for every chat on screen (`AgentTabStore.shownPageImages(but:)`): a moment
        /// after any new chat's first paint, at most one save in thirty seconds, and at quit.
        case launch
        /// A chat leaving the drawn keep (``AgentPageDrawnParking``): past the window's limit on a tab switch, or
        /// thirty seconds after it was parked.
        case parked
        /// A page about to be released (``AgentPaneHibernationCapture/frame()``).
        case released
    }

    /// Pictures asked for, by who asked.
    public private(set) var asked: [Use: Int] = [:]
    /// Pictures the main thread drew.
    public private(set) var drawnOnMain = 0
    /// Pictures another thread drew.
    public private(set) var drawnOffMain = 0
    /// Hover card pictures asked for (``AgentPaneView/cardPicture(maxPixelWidth:)``): one for each chat that leaves
    /// the screen on a tab or workspace switch, and one on a hover. In Chromium each is a PNG of the whole page, which
    /// the engine encodes on the main thread (50 to 150 ms each, 2026-12-07).
    public private(set) var cards = 0

    public init() {}

    mutating func asked(_ use: Use) { asked[use, default: 0] += 1 }

    mutating func askedCard() { cards += 1 }

    mutating func drew(onMain: Bool) {
        if onMain { drawnOnMain += 1 } else { drawnOffMain += 1 }
    }

    /// The counts as `debug.agent_pane pacer` reports them: `asked_<who>` for each ``Use``, `asked_card`,
    /// `drawn_on_main`, `drawn_off_main`.
    public var report: [String: Int] {
        var report = ["drawn_on_main": drawnOnMain, "drawn_off_main": drawnOffMain, "asked_card": cards]
        for use in Use.allCases { report["asked_\(use.rawValue)"] = asked[use, default: 0] }
        return report
    }
}
