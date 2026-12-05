/// How a picked tab or workspace color draws (Debug Settings `appearance.colorStyle`, the palette's
/// "Tab/Workspace Color Style" rows). Lawrence 2026-12-04: "we need to come up with better designs for tab/workspace
/// colors, show me many variations and i will pick the best one". Each style is one system: the palette the color
/// is drawn from, the mark a workspace row draws, and the mark a tab draws, so a sidebar and a tab bar in the same
/// style read as one design. ``current`` is what the app draws today (and keeps `workspaceColors.indicatorStyle`);
/// every other style is a prototype for Lawrence to pick from, switched live with no relaunch.
public nonisolated enum ColorStyle: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// Today's look: a quiet pill beside a workspace's name, a tinted tab icon.
    case current
    /// A full-height stripe on the row's leading edge; a short underline under a tab's title.
    case stripe
    /// A soft wash of the color over the whole row and the whole tab.
    case tintedRow
    /// A dot before the workspace's name; a dot on the corner of a tab's icon.
    case dot
    /// macOS Finder's tag colors and tag circle, after the workspace's name and on a tab's icon.
    case finderTag
    /// Liquid Glass: the row and tab take a vivid glass tint with a lit top edge.
    case glass
    /// Low-chroma pastels: a soft wash and a soft stripe that never shout.
    case pastel
    /// Accessible: colors told apart with any color vision (Okabe–Ito), at least 3:1 against the sidebar.
    case accessible
    /// The workspace's and the tab's name take the color, kept at 4.5:1 text contrast.
    case coloredTitle
    /// The color fades into the row from its leading edge and into the tab from its top.
    case fade

    public var tunableTitle: String { title }

    /// The style's short name.
    public var title: String {
        switch self {
        case .current: "Current"
        case .stripe: "Edge Stripe"
        case .tintedRow: "Tinted Row"
        case .dot: "Dot"
        case .finderTag: "Finder Tags"
        case .glass: "Glass Tint"
        case .pastel: "Pastel"
        case .accessible: "High Contrast"
        case .coloredTitle: "Colored Title"
        case .fade: "Fade"
        }
    }

    /// What the style draws, in one line (the palette row's subtitle).
    public var summary: String {
        switch self {
        case .current: "Today: a quiet pill by the name; tabs tint their icon."
        case .stripe: "A full-height stripe on the row's edge; a short underline under the tab title."
        case .tintedRow: "The whole row and tab washed in the color; stronger when selected."
        case .dot: "A dot before the name; a dot badge on the tab's icon."
        case .finderTag: "Finder's tag colors and tag circle, after the name and on the tab icon."
        case .glass: "A vivid glass tint with a lit top edge, for Liquid Glass."
        case .pastel: "Soft pastel colors: a light wash and a soft stripe."
        case .accessible: "Color-blind-safe colors at 3:1 or more; a bold stripe and underline."
        case .coloredTitle: "The name itself takes the color, kept at 4.5:1 text contrast."
        case .fade: "The color fades in from the row's leading edge and the tab's top."
        }
    }

    /// Where the style's colors come from.
    public var palette: ColorStylePalette {
        switch self {
        case .finderTag: .finder
        case .glass: .vivid
        case .pastel: .pastel
        case .accessible: .accessible
        default: .app
        }
    }

    /// The mark a tab with a color draws.
    public var tabMark: TabColorMark {
        switch self {
        case .current: .icon
        case .stripe: .underline
        case .tintedRow, .pastel: .fill
        case .dot, .finderTag: .badge
        case .glass: .glass
        case .accessible: .bar
        case .coloredTitle: .title
        case .fade: .fade
        }
    }

    /// Debug Settings > Sidebar and Window, "Tab/Workspace Color Style". DEV and NIGHTLY only; Release keeps
    /// ``current``.
    public static let tunable = Tunable<ColorStyle>.choice(
        "appearance.colorStyle", .sidebar, "Tab/Workspace Color Style",
        help: "How a workspace's and a tab's color draws: its palette, the workspace row's mark and the tab's mark. Applies at once.",
        default: .current, code: "ColorStyle.tunable")
}

/// Where a ``ColorStyle`` draws a color token from.
public nonisolated enum ColorStylePalette: String, Sendable, Hashable {
    /// cmux's own vibrant palette (`GroupColor.swatch`).
    case app
    /// The app palette with its chroma raised, for a translucent glass tint that stays vibrant over a busy backdrop.
    case vivid
    /// Low-chroma pastels at one lightness.
    case pastel
    /// macOS Finder's tag colors (the system colors).
    case finder
    /// Okabe–Ito's color-blind-safe set, its lightness fitted to 3:1 against the sidebar.
    case accessible
}

/// How a tab with a color shows it.
public nonisolated enum TabColorMark: String, Sendable, Hashable {
    /// The tab's icon takes the color (today).
    case icon
    /// A short rounded line under the title.
    case underline
    /// A bold line across the tab's whole bottom edge.
    case bar
    /// The tab's pill washed in the color.
    case fill
    /// A vivid glass tint with a lit top edge.
    case glass
    /// The color fades down from the tab's top.
    case fade
    /// A dot on the corner of the tab's icon.
    case badge
    /// The title takes the color.
    case title
}
