import AppKit

/// How a keyed dialog button draws the key that presses it (Lawrence 2026-11-16 on the quit dialog's "esc" and "↩"
/// chips: "still looks bad, come up with more variations, think about how linear would do it"). ``linearKbd`` is the
/// look every dialog draws (picked from the Keycap Playground, Lawrence 2026-11-16); the others stay in the playground
/// (``CmuxKeycapPlaygroundWindow``) to compare.
enum CmuxDialogKeycapStyle: String, CaseIterable, Sendable {
    /// The look before the pick: a plate the button's height less a 3 pt inset, its fill the title's ink at 14%.
    case plate
    /// Linear's shortcut hint, the look every dialog draws: a small 16 pt plate, a faint fill, the glyph at 11 pt,
    /// centred at the trailing end.
    case linearKbd
    /// No plate: the glyph after the title in the key hint's quieter ink, as a menu draws its keys.
    case plainGlyph
    /// A very faint fill (6%) with no border, the glyph a little dimmer.
    case faintFill
    /// A hairline outline with no fill.
    case hairline
    /// No plate, a smaller glyph at lower contrast, closer to the title.
    case quietSmall
    /// Only the default button shows its key, as a plain glyph; the others show none.
    case defaultOnly
    /// The buttons show no key; one caption under them names the keys.
    case outside

    /// Every number the style draws with, at the person's text size (`dialog.keycapLook`, cmux-design-core
    /// src/dialog/keycap.rs).
    /// Kept per (style, text size, button corner), so the keycap view's layout and paint pay a lookup, not a call.
    var look: CmuxDialogKeycapLook {
        let request = LookRequest(style: rawValue, userScale: Typography.userScale, buttonCornerRadius: CmuxDialogMetrics.keycapButtonCornerRadius)
        return Self.replies.value("dialog.keycapLook", request, else: CmuxDialogKeycapLook())
    }

    /// The looks and plate corners asked so far (a few styles, text sizes and plate sizes).
    private static let replies = DesignCore.Cache(limit: 512)

    /// The playground's name for the style.
    var title: String { look.title }
    /// What the style changes, one line.
    var note: String { look.note }
    /// Whether the key sits on a plate (fill or outline); otherwise it is the bare glyph.
    var hasPlate: Bool { look.hasPlate }
    /// From the title's end to the key.
    var gap: CGFloat { look.gap }
    /// From the key's end to the button's trailing edge.
    var trailing: CGFloat { look.trailing }
    /// The plate's fill: the title's ink at this alpha; 0 draws none.
    var fillAlpha: CGFloat { look.fillAlpha }
    /// The plate's 1 px outline: the title's ink at this alpha; 0 draws none.
    var borderAlpha: CGFloat { look.borderAlpha }
    /// The glyph's ink: the key hint's ink at this share of its alpha.
    var glyphAlpha: CGFloat { look.glyphAlpha }
    /// The glyph's point size, at the person's text size.
    var glyphSize: CGFloat { look.glyphSize }
    /// The glyph's weight: emphasis on a plate, regular as a bare glyph.
    var glyphWeight: NSFont.Weight { look.weight }
    /// The plate's height; nil fills the button less ``trailing`` above and below.
    var plateHeight: CGFloat? { look.plateHeight }
    /// The plate's room each side of the glyph.
    var platePadding: CGFloat { look.platePadding }

    /// Whether a button in `role` draws its key inside itself.
    func showsKey(for role: CmuxDialogButton.Role) -> Bool {
        role == .default ? look.defaultShowsKey : look.othersShowKey
    }

    /// The plate's corner for a plate `size` big (`dialog.keycapCornerRadius`): concentric with the button (its corner
    /// less the plate's inset from the end), at least ``CmuxDialogMetrics/keycapCornerFloor``, at most half the plate's
    /// height.
    func keycapCornerRadius(fitting size: CGSize) -> CGFloat {
        let request = CornerRequest(style: rawValue, width: size.width, height: size.height, userScale: Typography.userScale,
                                    buttonCornerRadius: CmuxDialogMetrics.keycapButtonCornerRadius)
        return Self.replies.value("dialog.keycapCornerRadius", request, else: 0)
    }

    private nonisolated struct LookRequest: Encodable {
        let style: String
        let userScale: CGFloat
        let buttonCornerRadius: CGFloat
    }

    private nonisolated struct CornerRequest: Encodable {
        let style: String
        let width: CGFloat
        let height: CGFloat
        let userScale: CGFloat
        let buttonCornerRadius: CGFloat
    }
}

/// How one ``CmuxDialogKeycapStyle`` draws (keycap.rs `KeycapLook`); all zero draws a bare glyph with no plate.
nonisolated struct CmuxDialogKeycapLook: Decodable, Sendable {
    var title = ""
    var note = ""
    var hasPlate = false
    /// The plate's fill: the title's ink at this alpha.
    var fillAlpha: CGFloat = 0
    /// The plate's outline: the title's ink at this alpha, 1 px; 0 draws none.
    var borderAlpha: CGFloat = 0
    /// The glyph's ink: the key hint's ink at this share of its alpha.
    var glyphAlpha: CGFloat = 1
    /// The glyph's point size, at the person's text size.
    var glyphSize: CGFloat = 0
    /// `emphasis` (a plate's glyph) or `regular` (a bare glyph, as a menu's).
    var glyphWeight = "regular"
    /// The plate's height; nil fills the button less ``trailing`` above and below.
    var plateHeight: CGFloat?
    var trailing: CGFloat = 0
    var gap: CGFloat = 0
    /// The plate's room each side of the glyph.
    var platePadding: CGFloat = 0
    var defaultShowsKey = true
    var othersShowKey = true

    /// ``glyphWeight`` as a font weight.
    var weight: NSFont.Weight { glyphWeight == "emphasis" ? TypeScale.emphasis : .regular }
}
