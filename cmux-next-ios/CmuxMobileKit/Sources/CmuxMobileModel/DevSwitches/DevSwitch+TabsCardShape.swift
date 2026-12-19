import Foundation

extension DevSwitch {
    /// What of its page a tab grid's card shows, and so its shape (CmuxTabsKit `TabsKitCardShape`;
    /// WorkspaceScreen reads it). "safari" is today's card, the top of the page in Safari's
    /// shape; the others are the prototypes that give the card the shape of what it shows, so a
    /// page zooms onto it at one scale (Aziz, 2026-12-17: the preview "has to be resized" because
    /// "the content it comes from isn't the same aspect ratio as it"). Debug and Demo builds start
    /// on "viewport" (A), the shape being tried (Aziz, 2026-12-18: "Let's try out A"); release
    /// builds always use "safari".
    public static let tabsCardShape = DevSwitch("tabs.cardShape", title: "Tab Card Shape", default: "viewport", [
        "safari": "Safari's card: the top of the page",
        "viewport": "A: what is between the bars",
        "page": "B: the whole screen",
        "pageThree": "C: the whole screen, three across",
    ])
}
