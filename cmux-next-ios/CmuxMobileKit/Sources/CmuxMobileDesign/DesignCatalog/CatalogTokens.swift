#if os(iOS) && DEBUG
import SwiftUI

// The Design Catalog's token set: the values of `cmux-next-ios/design/tokens.json` (the design system plan,
// DESIGN-SYSTEM.md), direction A (Quiet Glass) as written and direction B (Bold Ink) as its overrides. DEV
// builds only. Nothing outside the catalog reads these: the plan's phase 1 generates the real token code from
// tokens.json. Values here are data, copied 1:1 from the plan so the catalog shows what it proposes.

/// The design direction the catalog draws: `devswitch.design.direction` (`a`, the default, or `b`).
public enum CatalogDirection: String, CaseIterable, Identifiable, Sendable {
    case a
    case b

    public static let switchName = "design.direction"
    public static let storageKey = "devswitch.design.direction"

    public var id: String { rawValue }
    public var title: String { self == .a ? "A, Quiet Glass" : "B, Bold Ink" }
    public var short: String { self == .a ? "A" : "B" }

    /// The stored value, or A for a missing or unknown one.
    public init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .a }
}

/// A colour token with its four modes (tokens.json `$extensions.cmux.modes`): HC falls back to the plain mode.
struct ModeColor: Sendable {
    let dark: UInt32
    let light: UInt32
    var darkHC: UInt32?
    var lightHC: UInt32?

    init(_ dark: UInt32, _ light: UInt32, hc darkHC: UInt32? = nil, _ lightHC: UInt32? = nil) {
        self.dark = dark
        self.light = light
        self.darkHC = darkHC
        self.lightHC = lightHC
    }

    func rgba(dark isDark: Bool, highContrast: Bool) -> UInt32 {
        if isDark { return highContrast ? (darkHC ?? dark) : dark }
        return highContrast ? (lightHC ?? light) : light
    }

    var hasHighContrast: Bool { darkHC != nil || lightHC != nil }
}

extension Color {
    /// `0xRRGGBBAA`.
    init(catalogRGBA value: UInt32) {
        self.init(.sRGB,
                  red: Double((value >> 24) & 0xFF) / 255,
                  green: Double((value >> 16) & 0xFF) / 255,
                  blue: Double((value >> 8) & 0xFF) / 255,
                  opacity: Double(value & 0xFF) / 255)
    }
}

/// `#RRGGBB` or `#RRGGBBAA` for a caption.
func catalogHex(_ value: UInt32) -> String {
    let alpha = value & 0xFF
    let rgb = value >> 8
    return alpha == 0xFF ? String(format: "#%06X", rgb) : String(format: "#%06X%02X", rgb, alpha)
}

/// One named colour token in the catalog.
struct ColorTokenEntry: Identifiable, Sendable {
    let name: String
    let color: ModeColor
    let note: String
    var id: String { name }
}

/// Every colour token of tokens.json, by group, for direction A; `bOverrides` holds B's.
enum CatalogColors {
    // Grounds and surfaces.
    static let bg = ModeColor(0x000000FF, 0xFFFFFFFF)
    static let bgGrouped = ModeColor(0x000000FF, 0xF2F2F7FF)
    static let surface = ModeColor(0x1C1C1EFF, 0xFFFFFFFF)
    static let surfaceRaised = ModeColor(0x2C2C2EFF, 0xF2F2F7FF)
    static let sheet = ModeColor(0x1C1C1EFF, 0xFFFFFFFF)
    static let card = ModeColor(0x1C1C1EFF, 0xF2F2F7FF)
    static let codeBg = ModeColor(0x1C1C1EFF, 0xF5F5F7FF)
    static let bubble = ModeColor(0x2C2C2EFF, 0xEDEDEDFF)
    // Ink washes.
    static let fillRest = ModeColor(0xFFFFFF14, 0x0000000D)
    static let fillSelected = ModeColor(0xFFFFFF29, 0x00000017)
    static let fillPressed = ModeColor(0xFFFFFF38, 0x00000021)
    // Lines.
    static let separator = ModeColor(0x38383AFF, 0xC6C6C8FF, hc: 0x545458FF, 0x8E8E93FF)
    static let cardStroke = ModeColor(0xFFFFFF1A, 0x00000014, hc: 0xFFFFFF4D, 0x00000047)
    // Text.
    static let label = ModeColor(0xFFFFFFFF, 0x000000FF)
    static let label2 = ModeColor(0xEBEBF599, 0x3C3C4399, hc: 0xEBEBF5B3, 0x3C3C43BF)
    static let label3 = ModeColor(0xEBEBF54D, 0x3C3C434D, hc: 0xEBEBF56B, 0x3C3C4373)
    static let legal = ModeColor(0xEBEBF599, 0x3C3C43C7, hc: 0xEBEBF5B3, 0x3C3C43D9)
    // Accent (neutral ink).
    static let accent = ModeColor(0xFFFFFFFF, 0x000000FF)
    static let onAccent = ModeColor(0x000000FF, 0xFFFFFFFF)
    // Status.
    static let success = ModeColor(0x30D158FF, 0x34C759FF)
    static let danger = ModeColor(0xFF453AFF, 0xFF3B30FF)
    static let dangerText = ModeColor(0xFF453AFF, 0xD70015FF)
    static let warning = ModeColor(0xFFD60AFF, 0xFFCC00FF)
    static let needsYou = ModeColor(0xFF9F0AFF, 0xC93400FF)
    static let unread = ModeColor(0x0A84FFFF, 0x007AFFFF)
    static let offline = ModeColor(0x48484AFF, 0xC7C7CCFF)
    // Overlays.
    static let scrim = ModeColor(0x00000066, 0x00000033)
    static let shimmerBand = ModeColor(0xFFFFFF0F, 0x0000000A)
    // Diff.
    static let addText = ModeColor(0x3FB950FF, 0x1A7F37FF)
    static let delText = ModeColor(0xF85149FF, 0xCF222EFF)
    static let addRow = ModeColor(0x2EA04326, 0xDAFBE1FF)
    static let delRow = ModeColor(0xF8514926, 0xFFEBE9FF)
    static let addWord = ModeColor(0x2EA04366, 0xACEEBBFF)
    static let delWord = ModeColor(0xF8514966, 0xFFCECBFF)
    static let hunk = ModeColor(0xFFFFFF0A, 0xDDF4FF80)
    // Syntax fallback.
    static let keyword = ModeColor(0xFF7AB2FF, 0xAD3DA4FF)
    static let string = ModeColor(0xFC6A5DFF, 0xD12F1BFF)
    static let number = ModeColor(0xD9C97CFF, 0x272AD8FF)
    static let type = ModeColor(0x5DD8FFFF, 0x0B4F79FF)
    static let function = ModeColor(0x67B7A4FF, 0x326D74FF)
    static let comment = ModeColor(0x7F8C98FF, 0x707F8CFF)

    /// Direction B's colour overrides (tokens.json `directions.boldInk`).
    static let bBg = ModeColor(0x0A0A0BFF, 0xFAFAFAFF)
    static let bBgGrouped = ModeColor(0x0A0A0BFF, 0xF2F2F2FF)
    static let bSeparator = ModeColor(0xFFFFFF24, 0x00000024, hc: 0xFFFFFF40, 0x00000040)

    static func groups(_ direction: CatalogDirection) -> [(title: String, id: String, entries: [ColorTokenEntry])] {
        let b = direction == .b
        return [
            ("Grounds and surfaces", "grounds", [
                .init(name: "bg", color: b ? bBg : bg, note: b ? "B: off-black / off-white" : "Plain screens"),
                .init(name: "bgGrouped", color: b ? bBgGrouped : bgGrouped, note: "Inset-grouped screens"),
                .init(name: "surface", color: surface, note: "Grouped cells, cards in content"),
                .init(name: "surfaceRaised", color: surfaceRaised, note: "A surface on a surface"),
                .init(name: "sheet", color: sheet, note: "Full-height sheet ground"),
                .init(name: "card", color: card, note: "Transcript cards, tab-grid card body"),
                .init(name: "codeBg", color: codeBg, note: "Code card, inline code"),
                .init(name: "bubble", color: bubble, note: "The reader's own message"),
            ]),
            ("Ink washes and lines", "fills", [
                .init(name: "fill.rest", color: fillRest, note: "Model pill, input, secondary chip"),
                .init(name: "fill.selected", color: fillSelected, note: "Selected row or chip"),
                .init(name: "fill.pressed", color: fillPressed, note: "Held row or plain button"),
                .init(name: "separator", color: b ? bSeparator : separator, note: b ? "B: 14% hairline" : "0.5 pt list separator"),
                .init(name: "cardStroke", color: cardStroke, note: "Card and composer rim; HC: 1 pt edge"),
                .init(name: "scrim", color: scrim, note: "Behind a modal"),
                .init(name: "shimmerBand", color: shimmerBand, note: "Skeleton shimmer"),
            ]),
            ("Text and accent", "text", [
                .init(name: "label", color: label, note: "Primary text and glyphs"),
                .init(name: "label2", color: label2, note: "Second lines, values, times"),
                .init(name: "label3", color: label3, note: "Placeholders, chevrons, disabled"),
                .init(name: "legal", color: legal, note: "Small print"),
                .init(name: "accent", color: accent, note: "Neutral ink: primary, send, selected"),
                .init(name: "onAccent", color: onAccent, note: "Ink on an accent fill"),
            ]),
            ("Status", "status", [
                .init(name: "success", color: success, note: "Online, done, switch on"),
                .init(name: "danger", color: danger, note: "Destructive fills, error marks"),
                .init(name: "dangerText", color: dangerText, note: "Red words (4.5:1 in light)"),
                .init(name: "warning", color: warning, note: "Reconnecting, degraded"),
                .init(name: "needsYou", color: needsYou, note: "An agent waits on you"),
                .init(name: "unread", color: unread, note: "The unread dot (new)"),
                .init(name: "offline", color: offline, note: "Not reachable"),
            ]),
            ("Diff and syntax", "code", [
                .init(name: "diff.addText", color: addText, note: ""),
                .init(name: "diff.delText", color: delText, note: ""),
                .init(name: "diff.addRow", color: addRow, note: ""),
                .init(name: "diff.delRow", color: delRow, note: ""),
                .init(name: "diff.addWord", color: addWord, note: ""),
                .init(name: "diff.delWord", color: delWord, note: ""),
                .init(name: "diff.hunk", color: hunk, note: ""),
                .init(name: "syntax.keyword", color: keyword, note: ""),
                .init(name: "syntax.string", color: string, note: ""),
                .init(name: "syntax.number", color: number, note: ""),
                .init(name: "syntax.type", color: type, note: ""),
                .init(name: "syntax.function", color: function, note: ""),
                .init(name: "syntax.comment", color: comment, note: ""),
            ]),
        ]
    }

    /// The 13 team colours (dark, light).
    static let team: [(String, ModeColor)] = [
        ("red", ModeColor(0xFF453AFF, 0xFF3B30FF)), ("orange", ModeColor(0xFF9F0AFF, 0xFF9500FF)),
        ("yellow", ModeColor(0xFFD60AFF, 0xFFCC00FF)), ("green", ModeColor(0x30D158FF, 0x34C759FF)),
        ("mint", ModeColor(0x63E6E2FF, 0x00C7BEFF)), ("teal", ModeColor(0x40CBE0FF, 0x30B0C7FF)),
        ("cyan", ModeColor(0x64D2FFFF, 0x32ADE6FF)), ("blue", ModeColor(0x0A84FFFF, 0x007AFFFF)),
        ("indigo", ModeColor(0x5E5CE6FF, 0x5856D6FF)), ("purple", ModeColor(0xBF5AF2FF, 0xAF52DEFF)),
        ("pink", ModeColor(0xFF375FFF, 0xFF2D55FF)), ("brown", ModeColor(0xAC8E68FF, 0xA2845EFF)),
        ("gray", ModeColor(0x8E8E93FF, 0x8E8E93FF)),
    ]

    /// The Mac's default terminal palette (tokens.json `terminal.*`), dark then light: bg, fg, 16 ANSI.
    static let terminalDark: (bg: UInt32, fg: UInt32, ansi: [UInt32]) = (0x1E1E1EFF, 0xFFFFFFFF, [
        0x1A1A1AFF, 0xCC372EFF, 0x26A439FF, 0xCDAC08FF, 0x0869CBFF, 0x9647BFFF, 0x479EC2FF, 0x98989DFF,
        0x464646FF, 0xFF453AFF, 0x32D74BFF, 0xFFD60AFF, 0x0A84FFFF, 0xBF5AF2FF, 0x76D6FFFF, 0xFFFFFFFF,
    ])
    static let terminalLight: (bg: UInt32, fg: UInt32, ansi: [UInt32]) = (0xFEFFFFFF, 0x000000FF, [
        0x1A1A1AFF, 0xCC372EFF, 0x26A439FF, 0xCDAC08FF, 0x0869CBFF, 0x9647BFFF, 0x479EC2FF, 0x98989DFF,
        0x464646FF, 0xFF453AFF, 0x32D74BFF, 0xE5BC00FF, 0x0A84FFFF, 0xBF5AF2FF, 0x69C9F2FF, 0xFFFFFFFF,
    ])
}

/// The tokens one catalog frame draws with: direction, appearance and Increase Contrast resolved.
struct CatalogTokens {
    let direction: CatalogDirection
    let dark: Bool
    let highContrast: Bool
    let reduceTransparency: Bool

    var isB: Bool { direction == .b }

    func color(_ token: ModeColor) -> Color { Color(catalogRGBA: token.rgba(dark: dark, highContrast: highContrast)) }
    func rgba(_ token: ModeColor) -> UInt32 { token.rgba(dark: dark, highContrast: highContrast) }

    // Colours, with B's overrides.
    var bg: Color { color(isB ? CatalogColors.bBg : CatalogColors.bg) }
    var bgGrouped: Color { color(isB ? CatalogColors.bBgGrouped : CatalogColors.bgGrouped) }
    var surface: Color { color(CatalogColors.surface) }
    var surfaceRaised: Color { color(CatalogColors.surfaceRaised) }
    var card: Color { color(CatalogColors.card) }
    var codeBg: Color { color(CatalogColors.codeBg) }
    var bubble: Color { color(CatalogColors.bubble) }
    var sheet: Color { color(CatalogColors.sheet) }
    var fillRest: Color { color(CatalogColors.fillRest) }
    var fillSelected: Color { color(CatalogColors.fillSelected) }
    var fillPressed: Color { color(CatalogColors.fillPressed) }
    var separator: Color { color(isB ? CatalogColors.bSeparator : CatalogColors.separator) }
    var cardStroke: Color { color(CatalogColors.cardStroke) }
    var label: Color { color(CatalogColors.label) }
    var label2: Color { color(CatalogColors.label2) }
    var label3: Color { color(CatalogColors.label3) }
    var legal: Color { color(CatalogColors.legal) }
    var accent: Color { color(CatalogColors.accent) }
    var onAccent: Color { color(CatalogColors.onAccent) }
    var success: Color { color(CatalogColors.success) }
    var danger: Color { color(CatalogColors.danger) }
    var dangerText: Color { color(CatalogColors.dangerText) }
    var warning: Color { color(CatalogColors.warning) }
    var needsYou: Color { color(CatalogColors.needsYou) }
    var unread: Color { color(CatalogColors.unread) }
    var offline: Color { color(CatalogColors.offline) }
    var scrim: Color { color(CatalogColors.scrim) }
    var shimmerBand: Color { color(CatalogColors.shimmerBand) }

    // Radii (tokens.json `radius`, B: the Mac's control 8, card 12, composer 12, input 8).
    var radiusXS: CGFloat { 4 }
    var radiusTag: CGFloat { 6 }
    var radiusPress: CGFloat { 8 }
    var radiusAvatar: CGFloat { 10 }
    var radiusCodeBox: CGFloat { 12 }
    var radiusInput: CGFloat { isB ? 8 : 14 }
    var radiusCard: CGFloat { isB ? 12 : 20 }
    var radiusComposer: CGFloat { isB ? 12 : 24 }
    var radiusGroup: CGFloat { isB ? 12 : 26 }
    /// A rect button's corner in B; nil for A's capsule.
    var buttonRadius: CGFloat? { isB ? 8 : nil }

    // Sizes.
    var listRow: CGFloat { isB ? 56 : 60 }
    var listRowCompact: CGFloat { isB ? 44 : 48 }
    var hairline: CGFloat { isB ? 1 : 0.5 }

    /// Whether status shows as a solid chip (B) or a dot plus a tinted word (A).
    var statusChips: Bool { isB }

    /// Whether this direction's controls draw Liquid Glass (A) or opaque ink chrome (B). Reduce Transparency
    /// turns A's custom glass into `surface` plus `cardStroke` (DESIGN-SYSTEM.md §3.5).
    var drawsGlass: Bool { !isB && !reduceTransparency }
}

/// The type roles (tokens.json `type.role`): Dynamic Type text styles, B's weight and mono overrides applied.
enum CatalogTypeRole: String, CaseIterable, Identifiable {
    case largeTitle, heroTitle, welcomeTitle, sidebarTitle, sheetTitle, screenTitle, body, rowTitle, rowSubtitle,
         chip, toolRow, meta, sectionHeader, badge, legal, code, codeLabel, diffGutter, codeDigit

    var id: String { rawValue }

    /// Style, size/leading at Large, weight: the plan's table.
    var spec: String {
        switch self {
        case .largeTitle: "largeTitle 34/41 bold"
        case .heroTitle: "title 28/34 bold"
        case .welcomeTitle: "title 28/34 semibold"
        case .sidebarTitle: "title2 22/28 semibold"
        case .sheetTitle: "title3 20/25 semibold"
        case .screenTitle: "headline 17/22 semibold"
        case .body: "body 17/22 regular, prose +6"
        case .rowTitle: "body 17/22 regular"
        case .rowSubtitle: "subheadline 15/20 regular"
        case .chip: "subheadline 15/20 medium"
        case .toolRow: "subheadline 15/20 regular"
        case .meta: "footnote 13/18, mono digits"
        case .sectionHeader: "footnote 13/18 semibold"
        case .badge: "caption 12/16 semibold, mono digits"
        case .legal: "caption2 11/13 regular"
        case .code: "footnote mono 13/18"
        case .codeLabel: "footnote 13/18 medium"
        case .diffGutter: "caption2 mono 11/13"
        case .codeDigit: "title2 mono 22/28 medium"
        }
    }

    /// What B changes for this role, if anything.
    var bChange: String? {
        switch self {
        case .largeTitle: "B: heavy (800)"
        case .rowTitle: "B: semibold"
        case .sectionHeader: "B: mono 12 pt uppercase, +0.06 em"
        case .meta: "B: mono"
        default: nil
        }
    }

    var sample: String {
        switch self {
        case .largeTitle: "Chiefs"
        case .heroTitle: "No chats yet"
        case .welcomeTitle: "Welcome to cmux"
        case .sidebarTitle: "Manaflow"
        case .sheetTitle: "New workspace"
        case .screenTitle: "Release checklist"
        case .body: "The agent finished the migration and opened a PR."
        case .rowTitle: "Release checklist"
        case .rowSubtitle: "Waiting for your approval"
        case .chip: "Opus 5.5"
        case .toolRow: "Read DESIGN-SYSTEM.md"
        case .meta: "2 min ago · 12 files"
        case .sectionHeader: "Pinned"
        case .badge: "128"
        case .legal: "By continuing you agree to the Terms."
        case .code: "git push origin main"
        case .codeLabel: "swift"
        case .diffGutter: "1024"
        case .codeDigit: "482 913"
        }
    }

    func font(_ direction: CatalogDirection) -> Font {
        let b = direction == .b
        switch self {
        case .largeTitle: return .system(.largeTitle, weight: b ? .heavy : .bold)
        case .heroTitle: return .system(.title, weight: .bold)
        case .welcomeTitle: return .system(.title, weight: .semibold)
        case .sidebarTitle: return .system(.title2, weight: .semibold)
        case .sheetTitle: return .system(.title3, weight: .semibold)
        case .screenTitle: return .system(.headline, weight: .semibold)
        case .body: return .system(.body)
        case .rowTitle: return .system(.body, weight: b ? .semibold : .regular)
        case .rowSubtitle: return .system(.subheadline)
        case .chip: return .system(.subheadline, weight: .medium)
        case .toolRow: return .system(.subheadline)
        case .meta: return b ? .system(.footnote, design: .monospaced) : .system(.footnote).monospacedDigit()
        case .sectionHeader: return b ? .system(.caption, design: .monospaced, weight: .semibold) : .system(.footnote, weight: .semibold)
        case .badge: return .system(.caption, weight: .semibold).monospacedDigit()
        case .legal: return .system(.caption2)
        case .code: return .system(.footnote, design: .monospaced)
        case .codeLabel: return .system(.footnote, weight: .medium)
        case .diffGutter: return .system(.caption2, design: .monospaced)
        case .codeDigit: return .system(.title2, design: .monospaced, weight: .medium)
        }
    }
}

extension View {
    /// Applies a type role, with B's uppercase tracked section headers.
    func catalogType(_ role: CatalogTypeRole, _ direction: CatalogDirection) -> some View {
        let header = role == .sectionHeader && direction == .b
        return font(role.font(direction))
            .textCase(header ? .uppercase : nil)
            .tracking(header ? 0.72 : 0)
    }
}

/// The Environment-driven tokens: direction from the switch, appearance and contrast from the system.
struct CatalogTokensReader<Content: View>: View {
    @AppStorage(CatalogDirection.storageKey) private var stored = CatalogDirection.a.rawValue
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let content: (CatalogTokens) -> Content

    var body: some View {
        content(CatalogTokens(direction: CatalogDirection(stored: stored), dark: scheme == .dark,
                              highContrast: contrast == .increased, reduceTransparency: reduceTransparency))
    }
}
#endif
