import CmuxMetalTranscriptCore

/// The React agent pane's colors (webviews `conversation/conversation.css`, the host's theme tokens from
/// `AgentPaneTheme.swift` over cmux's default "Apple System Colors" themes), resolved over the page background.
/// Indices start after `ColorRole` so the renderer's own roles (selection, scroll indicator) keep theirs.
enum MacColor: UInt8, CaseIterable {
    case text = 64, muted, activity, inlineCodeBackground, card, cardRing, codeText, codeActions, bubble, link
    case rule, strongRule, tableRule, diffAddLine, diffDeleteLine, diffAddText, diffDeleteText, diffAddCount, diffDeleteCount
    case failure, comment, string, constant, keyword, function, type, tag, imageOutline
    case editCard, editCardRing, editBox, editAdd, editDelete

    var index: ColorIndex { rawValue }
}

enum MacAgentPanePalette {
    static func palette(dark: Bool) -> TranscriptPalette {
        let page = dark ? RGBA(hex: 0x1E1E1E) : RGBA(hex: 0xFEFFFF)
        var colors = [RGBA](repeating: RGBA(1, 0, 1), count: Int(MacColor.editDelete.rawValue) + 1)
        colors[Int(ColorRole.background.rawValue)] = page
        // The pane's `::selection` (desktop.css: the theme's selection colour) as it lands on the page, measured off a
        // React selection in a snapshot: opaque, under the glyphs, the text keeping its colour. Same when the window
        // is inactive (no `:window-inactive` rule; the measured window was not key).
        colors[Int(ColorRole.selection.rawValue)] = dark ? RGBA(hex: 0x3E6289) : RGBA(hex: 0xACD9FF)
        colors[Int(ColorRole.scrollIndicator.rawValue)] = dark ? RGBA(1, 1, 1, 0.38) : RGBA(0, 0, 0, 0.38)
        colors[Int(ColorRole.imageFill.rawValue)] = dark ? RGBA(hex: 0x272727) : RGBA(hex: 0xF4F5F5)
        let table: [MacColor: UInt32] = dark ? [
            .text: 0xFFFFFF, .muted: 0xAAAAAA, .activity: 0xA1A1A1, .inlineCodeBackground: 0x303030, .card: 0x272727,
            .cardRing: 0x353535, .codeText: 0xE9E9E9, .codeActions: 0xCECECE, .bubble: 0x3E3E3E, .link: 0x53A0FF,
            .rule: 0x303030, .strongRule: 0x424242, .tableRule: 0x323232, .diffAddLine: 0x29392B, .diffDeleteLine: 0x403332,
            .diffAddText: 0x33A945, .diffDeleteText: 0xDD7B75, .diffAddCount: 0x47DB5D, .diffDeleteCount: 0xFF6F67,
            .failure: 0xFF5F56, .comment: 0x979797, .string: 0x33A945, .constant: 0xCDAC08, .keyword: 0xB882D3,
            .function: 0x5799DC, .type: 0x479EC2, .tag: 0xDD7B75, .imageOutline: 0x3A3A3A,
            .editCard: 0x2A2A2A, .editCardRing: 0x434243, .editBox: 0x3F3F3F, .editAdd: 0x47B258, .editDelete: 0xE08882,
        ] : [
            .text: 0x000000, .muted: 0x616161, .activity: 0x6B6B6B, .inlineCodeBackground: 0xEAEBEB, .card: 0xF4F5F5,
            .cardRing: 0xE5E6E6, .codeText: 0x191A1A, .codeActions: 0x383838, .bubble: 0xDADBDB, .link: 0x0A66D7,
            .rule: 0xEAEBEB, .strongRule: 0xD5D6D6, .tableRule: 0xE7E8E8, .diffAddLine: 0xD6E5D9, .diffDeleteLine: 0xEEDAD9,
            .diffAddText: 0x1E832E, .diffDeleteText: 0xCC372E, .diffAddCount: 0x1B7429, .diffDeleteCount: 0xBC332B,
            .failure: 0xD13930, .comment: 0x464646, .string: 0x1E832E, .constant: 0x877205, .keyword: 0x9647BF,
            .function: 0x0869CB, .type: 0x377B97, .tag: 0xCC372E, .imageOutline: 0xE0E1E1,
            .editCard: 0xF5F6F6, .editCardRing: 0xDFE0E0, .editBox: 0xE4E5E5, .editAdd: 0x1B752A, .editDelete: 0xB83129,
        ]
        for (color, hex) in table { colors[Int(color.rawValue)] = RGBA(hex: hex) }
        return TranscriptPalette(colors: colors, background: page)
    }

    /// The shared highlighter's token roles in the pane's Shiki theme (`src/syntax-theme.ts`: ANSI slots).
    static func syntax(_ role: ColorRole) -> MacColor {
        switch role {
        case .keyword: return .keyword
        case .string: return .string
        case .comment: return .comment
        case .number: return .constant
        case .type: return .type
        default: return .codeText
        }
    }
}
