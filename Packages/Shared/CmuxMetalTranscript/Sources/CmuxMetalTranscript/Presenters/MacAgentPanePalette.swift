import CmuxMetalTranscriptCore

/// The React agent pane's colors (webviews `conversation/conversation.css`, the host's theme tokens from
/// `AgentPaneTheme.swift` over cmux's default "Apple System Colors" themes), resolved over the page background.
/// Indices start after `ColorRole` so the renderer's own roles (selection, scroll indicator) keep theirs.
enum MacColor: UInt8, CaseIterable {
    /// `cardRing`: every card's 1 px ring and the rules inside it (`--ds-surface-card-line`: the ink at 10% over the fill).
    case text = 64, muted, activity, inlineCodeBackground, card, cardRing, codeText, codeActions, bubble, link
    case rule, strongRule, tableRule, diffAddLine, diffDeleteLine, diffAddText, diffDeleteText, diffAddCount, diffDeleteCount
    case failure, comment, string, constant, keyword, function, type, tag, imageOutline
    case editCard, editBox, editAdd, editDelete, controlHover, controlPressed
    /// An error card's buttons: the primary's fill, its hover, its ink; the others' 1 px line.
    case actionFill, actionFillHover, actionInk, controlLine
    /// The selection fill fit to the surfaces under its ends (MacAgentPaneSelection), by surface set: bit 0 the page,
    /// bit 1 a prompt bubble, bit 2 a card. The page alone is `ColorRole.selection`.
    case selection2, selection3, selection4, selection5, selection6, selection7
    /// Shiki's `list` role (`punctuation.definition.list`, ANSI slot 9).
    case listMark
    /// Another agent's name chip (`--cv-chip-bg`, `--cv-chip-ink`) and the five sender tones' ink (agentTones.ts,
    /// subagents.css `--agent-tone-ink`).
    case agentTag, agentTagInk, tone0, tone1, tone2, tone3, tone4
    /// An opened message's card ring (`.cv-agentmsg__card`: the text at 12% over the card), and the plate of what the Chief showed its
    /// agent (`--cv-bubble`: the text at 5% over the page).
    case messageRing, contextFill
    /// A picture chip's outline over the picture (`.cv-thumb--sized .cv-thumb__img`: the text at 12%, translucent).
    case mediaOutline
    /// Behind a changed line's number (diffWeight.ts `DIFF_GUTTER_TINT`: 8% where its code has 14%), between a removed line's
    /// dashes, and a hunk's "unmodified lines" strip. The tints and the strip are translucent: the card's ring shows through.
    case diffAddGutter, diffDeleteGutter, diffDeleteGap, diffSeparator
    /// The edited-files card's ring where a file's lines run under it.
    case editCardEdge
    /// The thumb of an output's box (the muted ink at 38%), and the browser's own on an opened run's.
    case outputThumb, overlayThumb
    /// Translucent, as the page draws them: a link's underline at rest (40 % of the link), a path's dots (55 % of the text; of the
    /// muted ink on another machine's) and what a dot leaves over and under it, a chip's wash under the pointer.
    case linkLine, dots, halo, mutedDots, mutedHalo, badgeHover
    /// A chip's quieter words (78 % of the text), a footnote's number (79 %) and the line over the notes (4.5 %); a task's
    /// open box (the muted ink at 10 % and 45 %).
    case quietInk, noteInk, notesRule, taskFill, taskLine
    /// A quote's bar in a prompt (the muted ink at 58 %).
    case askedBar
    /// Shiki's roles for Markdown written in a fence (ANSI slots 10 to 14): code, bold, a heading, italic, a link.
    case inkRaw, inkStrong, inkHeading, inkSlant, inkLink
    /// What a prompt was sent with: a file's plate and ring, a picture's plate and outline, a plate under the pointer.
    case chipFill, chipLine, pieceBack, pieceOutline, pieceHover
    /// Its quiet words (68 % of the text), a pick's (88 %) and the ink on its number; the notes' plate; a clip's length and what
    /// that stands on.
    case softInk, strongInk, pageInk, notesFill, scrim, scrimInk
    /// The buttons in a table's corner, and inline code in a prompt's bubble (`--cv-bubble-ink-wash`).
    case tableTools, bubbleCodeBackground
    /// What a chart's bar says it is (`.cv-diagram__lang`: 70 % of the text).
    case chartInk
    /// Two rings on one pixel: a chart's card's and its source's.
    case ringTwice
    /// The rule over what came since the reader looked (unread.css `--unread-accent`: the theme's accent).
    case unread
    /// A comment on a reply's words: its mark (the theme's accent) and the number on it, and the wash behind the words (the accent
    /// at 24 %).
    case noteMark, noteMarkInk, noteWash
    /// What floats over the words: its fill, its line and what the pointer puts over the fill. The page's glass lets a blur of the
    /// words through; here it is over the page's colour alone, and opaque in a see-through window too. Its line stands inside its
    /// edge, `popoverRing` outside it. The near shadow of a popover (`--elevation-2`) and of a tooltip (`--elevation-1`), and the
    /// wide one under both.
    case popover, popoverLine, popoverHover, popoverShade, tooltipShade, popoverRing, popoverDrop
    /// What the pointer lays over an error card's other buttons (`.cv-turn-auth-action:hover`: the accent, which is the text's ink, at 10 %).
    case actionHover
    /// A name that opens its chat, under the pointer (AgentTag.css): its chip, the text at 16 %, and the ring over that, at 30 %.
    case senderHover, senderRing
    /// The dot of a result not seen yet, and the address of the page a command serves (`--agent-accent`).
    case accent

    var index: ColorIndex { rawValue }
}

/// The theme's colours as the agent page resolved them (webviews metalRows/colors.ts), by what each is for: the names of `MacColor`,
/// `page` and `selection`, each red, green and blue to 255 and the alpha to 1. What it leaves out keeps the default themes' colour.
public struct MacPageColors: Codable, Equatable, Sendable {
    public var dark: Bool
    public var roles: [String: [Double]]

    public init(dark: Bool, roles: [String: [Double]]) {
        self.dark = dark
        self.roles = roles
    }

    subscript(role: String) -> RGBA? {
        guard let color = roles[role], color.count == 4 else { return nil }
        return RGBA(Float(color[0] / 255), Float(color[1] / 255), Float(color[2] / 255), Float(color[3]))
    }
}

enum MacAgentPanePalette {
    static func palette(dark: Bool, selection base: RGBA, theme: MacPageColors? = nil) -> TranscriptPalette {
        let page = dark ? RGBA(hex: 0x1E1E1E) : RGBA(hex: 0xFEFFFF)
        var colors = [RGBA](repeating: RGBA(1, 0, 1), count: (MacColor.allCases.map { Int($0.rawValue) }.max() ?? 255) + 1)
        colors[Int(ColorRole.background.rawValue)] = page
        colors[Int(ColorRole.scrollIndicator.rawValue)] = dark ? RGBA(1, 1, 1, 0.38) : RGBA(0, 0, 0, 0.38)
        let table: [MacColor: UInt32] = dark ? [
            .text: 0xFFFFFF, .muted: 0xAAAAAA, .activity: 0xA1A1A1, .inlineCodeBackground: 0x303030, .card: 0x272727,
            .cardRing: 0x3D3D3D, .codeText: 0xE9E9E9, .codeActions: 0xCFCFCF, .bubble: 0x3E3E3E, .link: 0x53A0FF,
            .rule: 0x303030, .strongRule: 0x424242, .tableRule: 0x323232, .diffDeleteGap: 0x573D3C,
            .diffAddText: 0x33A945, .diffDeleteText: 0xDD7B75, .diffAddCount: 0x47DB5D, .diffDeleteCount: 0xFF6F67,
            .failure: 0xFF5F56, .comment: 0x979797, .string: 0x33A945, .constant: 0xCDAC08, .keyword: 0xB882D3,
            .function: 0x5799DC, .type: 0x479EC2, .tag: 0xDD7B75, .imageOutline: 0x3D3D3D,
            .editCard: 0x272727, .editBox: 0x383838, .editAdd: 0x47B258, .editDelete: 0xE08882,
            .controlHover: 0x343434, .controlPressed: 0x343434,
            .actionFill: 0xFFFFFF, .actionFillHover: 0xFFFFFF, .actionInk: 0x1E1E1E, .controlLine: 0x4A4A4A, .listMark: 0xFF5F56,
            .messageRing: 0x414141, .contextFill: 0x292929,
            .inkRaw: 0x32D74B, .inkStrong: 0xFFD60A, .inkHeading: 0x3198FF, .inkSlant: 0xC76EF4, .inkLink: 0x76D6FF,
            .chipLine: 0x505050, .pageInk: 0x1E1E1E, .notesFill: 0x323232, .scrimInk: 0xFFFFFF,
            .tableTools: 0xAAAAAA, .bubbleCodeBackground: 0x4D4D4D, .unread: 0xFFFFFF,
            .noteMark: 0xFFFFFF, .noteMarkInk: 0x1E1E1E, .popover: 0x1E1E1E, .chartInk: 0xBEBEBE,
            .actionHover: 0x3D3D3D, .senderHover: 0x424242, .senderRing: 0x7B7B7B, .accent: 0xFFFFFF,
        ] : [
            .text: 0x000000, .muted: 0x616161, .activity: 0x6B6B6B, .inlineCodeBackground: 0xEAEBEB, .card: 0xF4F5F5,
            .cardRing: 0xDBDCDC, .codeText: 0x181818, .codeActions: 0x363636, .bubble: 0xDADBDB, .link: 0x0A66D7,
            .rule: 0xEAEBEB, .strongRule: 0xD5D6D6, .tableRule: 0xE7E8E8, .diffDeleteGap: 0xECD1CF,
            .diffAddText: 0x1E832E, .diffDeleteText: 0xCC372E, .diffAddCount: 0x1B7429, .diffDeleteCount: 0xBC332B,
            .failure: 0xD13930, .comment: 0x464646, .string: 0x1E832E, .constant: 0x877205, .keyword: 0x9647BF,
            .function: 0x0869CB, .type: 0x377B97, .tag: 0xCC372E, .imageOutline: 0xDBDCDC,
            .editCard: 0xF4F5F5, .editBox: 0xE0E1E1, .editAdd: 0x1B752A, .editDelete: 0xB83129,
            .controlHover: 0xE5E6E6, .controlPressed: 0xE5E6E6,
            .actionFill: 0x000000, .actionFillHover: 0x000000, .actionInk: 0xFFFFFF, .controlLine: 0xCDCECE, .listMark: 0xD13930,
            .messageRing: 0xD7D8D8, .contextFill: 0xF1F2F2,
            .inkRaw: 0x1E812D, .inkStrong: 0x897100, .inkHeading: 0x0972DB, .inkSlant: 0xA04CCB, .inkLink: 0x3F7991,
            .chipLine: 0xC6C7C7, .pageInk: 0xFEFFFF, .notesFill: 0xE7E8E8, .scrimInk: 0xFFFFFF,
            .tableTools: 0x616161, .bubbleCodeBackground: 0xC9CACA, .unread: 0x000000,
            .noteMark: 0x000000, .noteMarkInk: 0xFEFFFF, .popover: 0xFEFFFF, .chartInk: 0x494949,
            .actionHover: 0xDBDCDC, .senderHover: 0xD5D6D6, .senderRing: 0x959696, .accent: 0x000000,
        ]
        for (color, hex) in table { colors[Int(color.rawValue)] = RGBA(hex: hex) }
        // Translucent, as the page has them (MetalTranscript/page-colors.json): a diff's lines and numbers are its add and
        // delete inks (diffTheme.ts diffColors) at 14% and 8%; the rest solved from the page's pixels (verify on 26550e7).
        let tints: [(MacColor, UInt32, Float)] = dark
            ? [(.diffAddLine, 0x33A945, 0.14), (.diffDeleteLine, 0xDD7B75, 0.14), (.diffAddGutter, 0x33A945, 0.08),
               (.diffDeleteGutter, 0xDD7B75, 0.08), (.diffSeparator, 0xFFFFFF, 0.022), (.editCardEdge, 0xFFFFFF, 0.102),
               (.outputThumb, 0xAAAAAA, 0.38), (.overlayThumb, 0xFFFFFF, 0.5), (.popoverShade, 0x000000, 0.16), (.tooltipShade, 0x000000, 0.12),
               (.popoverLine, 0xFFFFFF, 0.18), (.popoverRing, 0x000000, 0), (.popoverDrop, 0x000000, 0)]
            : [(.diffAddLine, 0x1E832E, 0.14), (.diffDeleteLine, 0xCC372E, 0.14), (.diffAddGutter, 0x1E832E, 0.08),
               (.diffDeleteGutter, 0xCC372E, 0.08), (.diffSeparator, 0x000000, 0.0165), (.editCardEdge, 0x000000, 0.1006),
               (.outputThumb, 0x616161, 0.38), (.overlayThumb, 0x000000, 0.5), (.popoverShade, 0x000000, 0.11), (.tooltipShade, 0x000000, 0.07),
               (.popoverLine, 0x000000, 0.141), (.popoverRing, 0x000000, 0.12), (.popoverDrop, 0x000000, 0.14)]
        // A prompt piece's hover: what, laid over the chip's plate (chipFill), makes the page's `--agent-control-hover`.
        let around = dark
            ? words(text: 0xFFFFFF, muted: 0xAAAAAA, link: 0x53A0FF, pieceHover: (0x585858, 0.0593))
            : words(text: 0x000000, muted: 0x616161, link: 0x0A66D7, pieceHover: (0xA4A4A4, 0.0635))
        for (color, hex, alpha) in tints + around { colors[Int(color.rawValue)] = RGBA(hex: hex, alpha: alpha) }
        // `--cv-chip-bg`: the text at 7% over the page; `--cv-chip-ink`: 53% text, 47% muted. A tone's ink: the
        // pane's terminal colour (`--agent-ansi-N`, lifted to read on the code card: slots 2, 5, 3, 6 are the syntax
        // roles' above, 13 lifted the same way) mixed toward the text, 72% of it on dark, 58% on light. React's
        // light green tone draws #114C1B, its dark one #6CC179 (cold-real chat on 907628b).
        colors[Int(MacColor.agentTag.rawValue)] = dark ? RGBA(hex: 0x2E2E2E) : RGBA(hex: 0xECEDED)
        colors[Int(MacColor.agentTagInk.rawValue)] = dark ? RGBA(hex: 0xD7D7D7) : RGBA(hex: 0x2E2E2E)
        let tones = [table[.string], table[.keyword], table[.constant], table[.type]].map { $0 ?? 0 } + [table[.inkSlant] ?? 0]
        for (n, tone) in tones.enumerated() {
            let share = dark ? 0.72 : 0.58, text = dark ? 255.0 : 0
            let mix = { (shift: UInt32) in UInt32((Double((tone >> shift) & 0xFF) * share + text * (1 - share)).rounded()) }
            colors[Int(MacColor.tone0.rawValue) + n] = RGBA(hex: mix(16) << 16 | mix(8) << 8 | mix(0))
        }
        colors[Int(MacColor.mediaOutline.rawValue)] = dark ? RGBA(1, 1, 1, 0.12) : RGBA(0, 0, 0, 0.12)
        // The theme's own, over the default ones above.
        var background = page
        if let theme {
            for color in MacColor.allCases { if let own = theme[String(describing: color)] { colors[Int(color.rawValue)] = own } }
            if let own = theme["page"] { background = RGBA(own.r, own.g, own.b) }
            colors[Int(ColorRole.background.rawValue)] = background
        }
        colors[Int(ColorRole.imageFill.rawValue)] = colors[Int(MacColor.card.rawValue)]
        let laid = { (over: RGBA, under: RGBA) in
            RGBA(over.r * over.a + under.r * (1 - over.a), over.g * over.a + under.g * (1 - over.a), over.b * over.a + under.b * (1 - over.a))
        }
        colors[Int(MacColor.ringTwice.rawValue)] = laid(colors[Int(MacColor.editCardEdge.rawValue)], colors[Int(MacColor.cardRing.rawValue)])
        colors[Int(MacColor.popover.rawValue)] = laid(colors[Int(MacColor.popover.rawValue)], background)
        colors[Int(ColorRole.text.rawValue)] = colors[Int(MacColor.text.rawValue)]
        // The pane's `::selection`: the theme's colour fit to what the selection's ends sit on (MacAgentPaneSelection).
        let rgb = { (color: RGBA) in MacAgentPaneSelection.RGB(r: Double(color.r), g: Double(color.g), b: Double(color.b)) }
        let surfaces = [MacColor.bubble, .card].map { rgb(colors[Int($0.rawValue)]) }, pageRGB = rgb(background)
        let base = theme?["selection"] ?? base, ink = rgb(colors[Int(MacColor.text.rawValue)]), baseRGB = rgb(base)
        for set in 1...7 {
            let under = [pageRGB, surfaces[0], surfaces[1]].enumerated().filter { set & (1 << $0.offset) != 0 }.map(\.element)
            let fill = MacAgentPaneSelection.rgba(MacAgentPaneSelection.fit(base: baseRGB, alpha: Double(base.a),
                                                                            surfaces: under, ink: ink))
            colors[Int(selectionIndex(set))] = fill
        }
        return TranscriptPalette(colors: colors, background: background)
    }

    /// What a reply's words have around them, each a share of an ink (chips.css, startedSessions.css, conversation.css).
    private static func words(text: UInt32, muted: UInt32, link: UInt32, pieceHover: (UInt32, Float)) -> [(MacColor, UInt32, Float)] {
        [(.linkLine, link, 0.4), (.dots, text, 0.55), (.halo, text, 0.14), (.mutedDots, muted, 0.55), (.mutedHalo, muted, 0.14),
         (.badgeHover, text, 0.087), (.quietInk, text, 0.78), (.noteInk, text, 0.79), (.notesRule, text, 0.045), (.taskFill, muted, 0.1),
         (.taskLine, muted, 0.45), (.askedBar, muted, 0.58), (.pieceBack, text, 0.08), (.pieceOutline, text, 0.16),
         (.chipFill, text, 0.02), (.pieceHover, pieceHover.0, pieceHover.1), (.softInk, text, 0.68), (.strongInk, text, 0.88),
         (.scrim, 0x000000, 0.55), (.noteWash, text, 0.24), (.popoverHover, text, 0.11)]
    }

    /// The palette entry of the selection fill over surface set `set` (bit 0 page, 1 bubble, 2 card).
    static func selectionIndex(_ set: Int) -> ColorIndex {
        set <= 1 ? ColorRole.selection.rawValue : MacColor.selection2.rawValue + UInt8(set - 2)
    }

    /// The pane's Shiki roles (`src/syntax-theme.ts`: ANSI slots 8, 2, 3, 5, 4, 6, 9, 1) as palette colours.
    static func syntax(_ role: MacAgentPaneSyntax.Role) -> MacColor {
        switch role {
        case .comment: return .comment
        case .string: return .string
        case .constant: return .constant
        case .keyword: return .keyword
        case .function: return .function
        case .type: return .type
        case .list: return .listMark
        case .deleted: return .tag
        }
    }

    /// The colour of a run the page read (``CodeInk/Run/color``): 1 + its slot of the terminal's palette (`--agent-ansi-N`); nil: the
    /// colour of the words around it.
    static func ink(_ color: UInt8) -> MacColor? {
        switch Int(color) - 1 {
        case 1: .tag
        case 2: .string
        case 3: .constant
        case 4: .function
        case 5: .keyword
        case 6: .type
        case 8: .comment
        case 9: .listMark
        case 10: .inkRaw
        case 11: .inkStrong
        case 12: .inkHeading
        case 13: .inkSlant
        case 14: .inkLink
        case 15: .failure
        default: nil
        }
    }
}
