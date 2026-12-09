public import CmuxNextDesign

/// How a sidebar group header draws (`sidebar.groupHeader`, cx-7yywz). cg-design-judge's sidebar
/// Thunderdome (2026-10-14, 108 blind bouts) found the solid pastel band the loudest thing in the
/// sidebar; the quieter looks keep the name and the group's color line. The band stays the
/// default until Leo and Lawrence pick one (Lawrence 2026-10-11 chose the band, cx-qno.22).
public nonisolated enum SidebarGroupHeaderStyle: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// The solid rounded bar in the group's color (cx-qno.22).
    case band
    /// The name in primary ink, and the group's color only as the dot where its line starts.
    case line
    /// The name in the group's color, with the dot.
    case tinted
    /// A faint wash of the group's color behind the name in primary ink, with the dot.
    case wash

    public var tunableTitle: String {
        switch self {
        case .band: "Solid band"
        case .line: "Name and color line"
        case .tinted: "Tinted name and color line"
        case .wash: "Faint wash and color line"
        }
    }

    public static let tunable = Tunable<SidebarGroupHeaderStyle>.choice(
        "sidebar.groupHeader", .sidebar, "Group header",
        help: "How a group header draws: the solid band in the group's color, or quieter looks that keep the name and the group's color line.",
        default: .band, code: "SidebarGroupHeaderStyle.tunable")
}

/// Where a sidebar group's members' line sits against its header (`sidebar.groupLineLayout`, Debug). Leo
/// 2026-10-23, on the line: "The thhin purple liine is the group!!!! The point is why did it get so ovff
/// CENTER ... Plus the shaping on it... What happened to it being pushed to the left!?" Every layout places
/// the line from the pill edge its header and members share (`SidebarStyle.groupRailOffset`) and draws Chrome's
/// shape: 2 pt, flat ends, the header bar's color. The header and members keep the ungrouped rows' left edge in
/// every layout.
public nonisolated enum SidebarGroupLineLayout: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// The line in its lane left of the header bar's edge, beside the members and clear of their fills, a cut below
    /// the bar.
    case edge
    /// Leo's join option ("option to just.. join the line would be cute", "it should all be lined up on the
    /// left"): as `edge`, with no cut, the bar's bottom-left corner square: bar and line read as one L.
    case joined
    /// Chrome's corner (Leo 2026-10-19: the line about 4 to 5 pt inside the header's left edge): the header reaches
    /// `SidebarStyle.groupLineCornerInset` further left, so the line runs out from under its rounded corner, a cut below.
    case inside

    public var tunableTitle: String {
        switch self {
        case .edge: "At the header's left edge"
        case .joined: "Joined to the header"
        case .inside: "Inside the header's corner"
        }
    }

    public static let tunable = Tunable<SidebarGroupLineLayout>.choice(
        "sidebar.groupLineLayout", .sidebar, "Group line",
        help: "Where a group's members' line sits: at the header's left edge, joined to the header as one shape, or inside the header's left corner.",
        default: .edge, code: "SidebarGroupLineLayout.tunable")
}

/// How a group with no color still reads as a group (`sidebar.noColorGroup`): one untinted glass pane behind its header and
/// its members, no hue and no indent. Leo 2026-11-05: "if you're gonna allow the no color option ... you might as well
/// have it be at least slightly distinguishing from, like, literally depicting it as if it were unhovered", "a
/// differently highlighted, differently refracted, differently transparented thing ... a grouped up thing", and "we're
/// not necessarily into that indentation thing". A colored group draws as before in every look.
public nonisolated enum SidebarNoColorGroupLook: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// Untinted glass: the `group` surface role's veil and rim (`SurfaceRole.group`), a glass header's pane with no color.
    case glass
    /// The role's veil alone, no rim.
    case tray
    /// The role's veil lit from the header: the rim's top light behind it, fading down the members.
    case lit
    /// Nothing: the header and members draw as plain rows (the look since #32198).
    case plain

    public var tunableTitle: String {
        switch self {
        case .glass: "Untinted glass"
        case .tray: "Faint tray"
        case .lit: "Lit from the header"
        case .plain: "Plain rows"
        }
    }

    public static let tunable = Tunable<SidebarNoColorGroupLook>.choice(
        "sidebar.noColorGroup", .sidebar, "Group with no color",
        help: "How a group with no color reads as a group: a faint neutral surface behind its header and members, or plain rows.",
        default: .glass, code: "SidebarNoColorGroupLook.tunable")
}
