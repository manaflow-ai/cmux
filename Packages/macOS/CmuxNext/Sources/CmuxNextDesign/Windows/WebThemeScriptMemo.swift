/// One owner's last web theme and its ``WebTheme/applyScript``, encoded once per theme. A page host builds its
/// theme on every park, unpark and redraw, and the theme changes far less often than that: building a
/// ``WebTheme`` and comparing it with the last one costs a fraction of its sorted JSON encode
/// (``WebTheme/payloadJSON``), so an unchanged theme encodes nothing. The theme's own value is the key: it holds
/// every input the payload encodes (scope tokens, surface, settings, motion, wallpaper light), where no one
/// generation counter covers them all.
///
/// An instance property of the theme's owner (a page view), never shared through a static.
public final class WebThemeScriptMemo {
    private var theme: WebTheme?
    private var script = ""
    /// How many times this owner's theme was encoded, and built and passed here (tests read them).
    public private(set) var encodes = 0
    public private(set) var builds = 0

    public init() {}

    /// `theme`'s apply script: the one already made when `theme` equals the last theme, else encoded now. The
    /// same string comes back while the theme stays the same, so a caller's compare of two of them is cheap.
    public func applyScript(_ theme: WebTheme) -> String {
        builds += 1
        guard theme != self.theme else { return script }
        self.theme = theme
        script = theme.applyScript
        encodes += 1
        return script
    }
}
