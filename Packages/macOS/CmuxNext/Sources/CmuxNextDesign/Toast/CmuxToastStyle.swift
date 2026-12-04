/// One toast design from the Toast Playground (Lawrence 2026-11-13: "we need to improve all our
/// toasts/prompts, make a swift playground for me to pick my favorite"). The pick
/// (``CmuxToastStyleStore``) is the style of every toast and prompt the app draws; ``standard`` is
/// today's look and the default until the person picks.
public nonisolated enum CmuxToastStyle: String, Sendable, CaseIterable, Hashable, Codable {
    /// Today's toast: the veil-tinted glass, the toast role's corners, a text action, rising in.
    case standard
    /// A Liquid Glass pill with round ends, clear glass, popping in.
    case capsule
    /// One short line in the caption font, tight padding.
    case compact
    /// A card with the tone's icon and the detail as a second line.
    case iconCard
    /// The primary action as an accent-filled button.
    case filledAction
    /// The close button shows only under the pointer.
    case hoverClose
    /// The close button sits in a ring that empties over the toast's time.
    case progressRing
    /// Bottom trailing corner, sliding in from the edge.
    case trailing
    /// A bar in the tone's color on the leading edge.
    case accentTinted
    /// An opaque surface, no glass, popping in.
    case solid
    /// An opaque surface in the window's background color, a 1 px edge, the button corner, no shadow, no glass:
    /// for themes (Leo 2026-11-22: "the toast is this awkward pill glass. im not sure if it should be that rounded.").
    case flat
    /// Toasts v2 (Settings > Advanced > Experiments, `experiments.toastsV2`): one quiet glass line, a mark in the
    /// tone's color (a spinner while working), the action as a small ink-filled button. A working toast
    /// turns into its result in place.
    case v2
    /// Today's toast on the glass every other floating surface draws (``OverlayGlassVariant/picked``,
    /// `.appKitRegular`: Apple's Liquid Glass as it ships, no veil, no second rim), so toasts, dialogs and sheets
    /// read as one material (RFD 0207). A Toast Playground option only: ``standard`` stays the default, and
    /// making this the default needs Leo's word.
    case overlayGlass
    /// The menus' Liquid Glass (``MenuStyle/liquidGlass``): the same glass, corner and ink, so a toast and a
    /// menu read as one design system (Lawrence, 2026-12-04: "we need to redesign the toasts as well").
    case menuLiquidGlass
    /// The menus' Spacious (``MenuStyle/spacious``, Lawrence's pick among the menu styles): rounder, roomier glass.
    case menuSpacious
    /// Whatever menu style is picked (``DesignSettings/menuStyle``): toasts follow the menus.
    case matchesMenus

    /// The style's name in the playground.
    public var title: String {
        switch self {
        case .standard: "Standard (today)"
        case .capsule: "Liquid Glass capsule"
        case .compact: "Compact one-line"
        case .iconCard: "Two lines with icon"
        case .filledAction: "Filled action button"
        case .hoverClose: "Close on hover"
        case .progressRing: "Countdown ring"
        case .trailing: "Bottom trailing"
        case .accentTinted: "Accent bar"
        case .solid: "Solid, no glass"
        case .flat: "Flat"
        case .v2: "Toasts v2: mark and ink Undo"
        case .overlayGlass: "Overlay glass: matches dialogs and sheets"
        case .menuLiquidGlass: "Menus: Liquid Glass"
        case .menuSpacious: "Menus: Spacious"
        case .matchesMenus: "Same as the menu style"
        }
    }

    /// One line on what the style is, under its name in the playground.
    public var summary: String {
        switch self {
        case .standard: "Today's toast: veil-tinted glass, rounded corners, text action, rises from the bottom."
        case .capsule: "Clear Liquid Glass pill with round ends; grows in from 95% about its center."
        case .compact: "Caption-size text and tight padding: the least room a toast can take."
        case .iconCard: "Leading icon in the tone's color; the detail shows as a second line."
        case .filledAction: "The primary action is an accent-filled button, the rest stay quiet."
        case .hoverClose: "No close button until the pointer is on the toast: a calmer resting state."
        case .progressRing: "A ring around the close button empties as the toast's time runs out."
        case .trailing: "Rests at the bottom trailing corner, out of the work's center; slides in from the edge."
        case .accentTinted: "A bar in the tone's color on the leading edge: errors read red at a glance."
        case .solid: "Opaque theme surface, no glass: the most legible over a busy page."
        case .flat: "The window's background color, a 1 px edge, the button corner, no shadow."
        case .v2: "Quiet glass, a mark in the tone's color (a spinner while working), Undo as a small ink-filled button."
        case .overlayGlass: "Today's toast on the glass the other overlays draw: clear Liquid Glass, no veil, no second rim."
        case .menuLiquidGlass: "The menus' Liquid Glass: the same glass, 12 pt corner and quiet ink as a menu."
        case .menuSpacious: "The menus' Spacious: veiled glass, an 18 pt corner, the strong shadow."
        case .matchesMenus: "Takes the picked menu style's material, corner and highlight, so toasts change with the menus."
        }
    }

    /// What the style draws.
    public var look: CmuxToastLook {
        var look = CmuxToastLook()
        switch self {
        case .standard: break
        case .capsule:
            look.shape = .capsule
            look.glass = .liquid
            look.entrance = .pop
        case .compact: look.compact = true
        case .iconCard:
            look.showsIcon = true
            look.showsDetailLine = true
        case .filledAction: look.fillsAction = true
        case .hoverClose: look.closeOnHover = true
        case .progressRing: look.showsCountdown = true
        case .trailing:
            look.placement = .bottomTrailing
            look.entrance = .slide
        case .accentTinted: look.accentBar = true
        case .solid:
            look.solid = true
            look.entrance = .pop
        case .flat:
            look.solid = true
            look.flat = true
        case .v2:
            look.marksTone = true
            look.inkAction = true
        case .overlayGlass: look.glass = CmuxToastGlass.matching(OverlayGlassVariant.picked)
        case .menuLiquidGlass: return CmuxToastLook(menu: .liquidGlass)
        case .menuSpacious: return CmuxToastLook(menu: .spacious)
        case .matchesMenus:
            look = CmuxToastLook(menu: .current)
            look.followsMenus = true
        }
        return look
    }

    /// What the style draws now: ``look``, but ``matchesMenus`` reads the menu style picked now.
    @MainActor public var resolvedLook: CmuxToastLook {
        guard self == .matchesMenus else { return look }
        var look = CmuxToastLook(menu: DesignSettings.shared.menuStyle)
        look.followsMenus = true
        return look
    }
}
