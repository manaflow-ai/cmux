#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings > Appearance's Light / Dark / System cards, in the style the DEV switch
/// `settings.appearanceCards` picks (``AppearanceCardStyle``, I39). ``AppearanceCardStyle/current``
/// is today's ``AppearanceTiles``, unchanged; release builds always draw it.
struct AppearanceCards: View {
    @Binding var selection: AppearanceMode
    let style: AppearanceCardStyle

    var body: some View {
        Group {
            if style == .current {
                AppearanceTiles(selection: $selection)
            } else {
                AppearanceCardPicker(selection: $selection, style: style)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.appearance.cards.\(style.rawValue)")
    }
}

/// cmux's own card directions: three cards in a row, each a miniature of cmux in that look, the chosen
/// one ringed in the accent with a gap (concentric with the card) and lit inside (the miniature's own
/// "this one is live" detail: a focused cursor, a key window, the chevron in the icon's gradient).
/// At accessibility text sizes the cards stack, each beside its name, so the names never squeeze.
struct AppearanceCardPicker: View {
    @Binding var selection: AppearanceMode
    let style: AppearanceCardStyle
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The type-led card's name, growing with the person's text size.
    @ScaledMetric(relativeTo: .body) private var nameSize: CGFloat = 13

    static let radius: CGFloat = 12
    static let ringGap: CGFloat = 3
    static let ringWidth: CGFloat = 2

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(spacing: 16) {
                ForEach(AppearanceMode.allCases) { mode in
                    button(mode) { stackedRow(mode) }
                }
            }
            .padding(.vertical, 4)
        } else {
            HStack(alignment: .top, spacing: 14) {
                ForEach(AppearanceMode.allCases) { mode in
                    button(mode) { column(mode) }
                }
            }
        }
    }

    private func button<Label: View>(_ mode: AppearanceMode, @ViewBuilder label: () -> Label) -> some View {
        let selected = mode == selection
        return Button {
            selection = mode
            theme.haptics.selection()
        } label: {
            label()
        }
        .buttonStyle(.cmuxPressFill)
        .accessibilityLabel(Text(mode.title))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.appearance.card.\(mode.rawValue)")
    }

    /// A card over its name (the type-led card is its own name).
    private func column(_ mode: AppearanceMode) -> some View {
        let selected = mode == selection
        return VStack(spacing: 8) {
            card(mode, selected: selected, name: min(nameSize, 15))
                .frame(height: style == .type ? 76 : 64)
            if style != .type {
                Text(mode.title)
                    .font(theme.type.meta.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? theme.colors.label : theme.colors.label2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Accessibility sizes: the card at a fixed size beside its name, which wraps rather than shrinks.
    private func stackedRow(_ mode: AppearanceMode) -> some View {
        let selected = mode == selection
        return HStack(spacing: 16) {
            if style == .type {
                card(mode, selected: selected, name: min(nameSize, 34))
                    .frame(maxWidth: .infinity)
                    .frame(height: min(nameSize, 34) * 2.6)
            } else {
                card(mode, selected: selected, name: 13)
                    .frame(width: 112, height: 72)
                Text(mode.title)
                    .font(theme.type.rowTitle.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? theme.colors.label : theme.colors.label2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// The miniature, clipped to the card, with its hairline and the selection ring outside it.
    private func card(_ mode: AppearanceMode, selected: Bool, name: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        let ringInset = Self.ringGap + Self.ringWidth
        return AppearanceCardMiniature(style: style, mode: mode, selected: selected, nameSize: name)
            .clipShape(shape)
            .overlay { shape.strokeBorder(theme.colors.separator, lineWidth: 0.5) }
            .overlay {
                RoundedRectangle(cornerRadius: Self.radius + ringInset, style: .continuous)
                    .strokeBorder(theme.colors.accent, lineWidth: Self.ringWidth)
                    .padding(-ringInset)
                    .opacity(selected ? 1 : 0)
            }
            .animation(theme.motion.snap.animation.unlessReduceMotion, value: selected)
            .accessibilityHidden(true)
    }
}

/// One card's picture in `style` (never ``AppearanceCardStyle/current``, which is ``AppearanceTiles``).
struct AppearanceCardMiniature: View {
    let style: AppearanceCardStyle
    let mode: AppearanceMode
    let selected: Bool
    let nameSize: CGFloat

    var body: some View {
        switch style {
        case .current, .prompt: PromptCard(mode: mode, selected: selected)
        case .workspace: WorkspaceCard(mode: mode, selected: selected)
        case .chevron: ChevronCard(mode: mode, selected: selected)
        case .type: TypeCard(mode: mode, selected: selected, nameSize: nameSize)
        case .glass: GlassCard(mode: mode, selected: selected)
        }
    }
}

/// A card's fixed colors: a Light card is light, a Dark card dark, whatever the app's own look.
struct CardPalette {
    let page: Color
    let chrome: Color
    let ink: Color
    let dim: Color
    let faint: Color
    /// Text that must stay readable without being the chosen one (at least 4.5:1 on `page`).
    let muted: Color

    static var light: CardPalette { CardPalette(page: Color(hex: "#FFFFFF"), chrome: Color(hex: "#F2F2F7"), ink: Color(hex: "#1C1C1E"),
                                   dim: Color(hex: "#AEAEB2"), faint: Color(hex: "#D1D1D6"), muted: Color(hex: "#6C6C70")) }
    static var dark: CardPalette { CardPalette(page: Color(hex: "#0B0B0D"), chrome: Color(hex: "#1C1C1E"), ink: Color(hex: "#F2F2F7"),
                                  dim: Color(hex: "#636366"), faint: Color(hex: "#3A3A3C"), muted: Color(hex: "#98989D")) }

    /// The app icon's chevron gradient (`LaunchMark`: cyan at the top left to indigo at the point).
    static var brand: LinearGradient {
        LinearGradient(colors: [Color(hex: "#06CDFF"), Color(hex: "#536DF3")], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    /// The glow under a lit chevron.
    static var glow: Color { Color(hex: "#3C8CFF") }
}
#endif
