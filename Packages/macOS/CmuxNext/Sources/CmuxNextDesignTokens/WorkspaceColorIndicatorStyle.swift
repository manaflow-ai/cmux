/// `workspaceColors.indicatorStyle` (#25653): how a workspace's color shows on its sidebar row.
/// `dot` is the default (2026-12-09: a glass-tinted row read as a group header, Aziz 2026-12-07); `glass`
/// (Lawrence's pick of the color styles in #75022) tints the row with a glass wash of the color, lit along its top edge (a colored tab draws the same tint in
/// every style: tab colors have no setting of their own); `dot` draws the color as the row's swatch before its name, `leftRail` (classic's look)
/// as a bar down the row's leading edge, in the row's leading inset so its title keeps the
/// one left edge, `fill` as the whole row's background, so a colored workspace
/// (one an agent marked ready for review, say) reads at a glance. A symbol or emoji icon keeps
/// its tint in every style.
public nonisolated enum WorkspaceColorIndicatorStyle: String, Hashable, Sendable, CaseIterable {
    case glass
    case dot
    case leftRail
    case fill

    /// The value cmux.json names, or classic's: `solidFill` is `fill`, and classic's legacy styles
    /// (which classic normalizes to its rail) are `leftRail`, so a classic config carries over.
    public init?(setting value: String) {
        switch value {
        case "solidFill": self = .fill
        case "rail", "border", "wash", "lift", "typography", "washRail", "blueWashColorRail": self = .leftRail
        default: self.init(rawValue: value)
        }
    }
}
