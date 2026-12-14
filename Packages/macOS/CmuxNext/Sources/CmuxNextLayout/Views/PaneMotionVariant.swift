public import CmuxNextDesign

/// Debug alternatives for splitting, closing, zooming and unzooming panes (`PaneCommitMotion.Act.spring(_:)`).
///
/// Every choice reuses Motion tokens and the same fixed-size content hosts.
/// The standard choice preserves the shipping motion until dogfood selects a preset.
public nonisolated enum PaneMotionVariant: String, Sendable, CaseIterable, TunableChoice {
    /// The tokens of the motion pairs (`MotionPair.pane`, `MotionPair.zoom`): `split` for a split
    /// and `paneClose` for a close, `zoom` for a zoom and `unzoom` for the way back. Each exit ends
    /// sooner than its enter.
    case standard
    /// A close runs the split's own spring backwards: the same time both ways.
    case matched
    /// Short, critically damped movement with no overshoot.
    case crisp
    /// A close shows in one frame, with no move; a split, a zoom and an unzoom move as in the standard choice.
    case snap

    public var tunableTitle: String {
        switch self {
        case .standard: "Current"
        case .matched: "Matched close"
        case .crisp: "Crisp"
        case .snap: "Snap close"
        }
    }

    /// A close's spring: the closed pane's neighbours springing into its space; nil: the close shows in one frame.
    /// The standard one is a split run backwards (plans/cmux-next/close-animation/DESIGN.md) in 75% of the split's
    /// time: the exit of `MotionPair.pane`.
    var closeSpring: MotionSpring? {
        switch self {
        case .standard: .paneClose
        case .matched: .split
        case .crisp: .disappear
        case .snap: nil
        }
    }

    /// A split's spring: the new pane growing in while its chain makes room.
    var splitSpring: MotionSpring {
        switch self {
        case .standard, .matched, .snap: .split
        case .crisp: .move
        }
    }

    /// A zoom's spring: the pane growing to fill its screen.
    var expandSpring: MotionSpring {
        switch self {
        case .standard, .matched, .snap: .zoom
        case .crisp: .move
        }
    }

    /// An unzoom's spring: the zoomed pane going back to its place. The standard one is the exit
    /// of `MotionPair.zoom`, 75% of the zoom's time.
    var restoreSpring: MotionSpring {
        switch self {
        case .standard, .matched, .snap: .unzoom
        case .crisp: .move
        }
    }
}
