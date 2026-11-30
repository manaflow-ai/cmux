/// Where the embedded page's status scrim is solid and where it fades.
///
/// The scrim covers the page from the top down to its top inset (`insets.top`),
/// the line row 0 rests on. Under a top bar that line is the bar's (or the
/// collapsed pill's) bottom plus an 8 pt gap (`PageChromeInsets.contentGap`).
/// An 18 pt fade ending at the inset reached up past the bar into that gap, and
/// the scrollback row above row 0 showed through it, half cut by the bar, at
/// rest: an extra row above the terminal that clashed with the bar (Leo
/// 2026-11-29: "there's an extra row above and the thing clashes"). So the
/// scrim is solid all the way down to the inset: no row above row 0 shows, at
/// rest or with the bar collapsed.
enum TerminalStatusScrim {
    /// The gradient's stops for its colors [solid, solid, clear]: solid to the bottom edge.
    static let locations: [Double] = [0, 1, 1]
}
