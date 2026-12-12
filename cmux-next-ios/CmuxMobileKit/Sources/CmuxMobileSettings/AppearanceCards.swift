#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings > Appearance's Light / Dark / System cards (I39; Aziz picked this direction, "Workspace",
/// on 2026-12-04): each card is a cmux window on the Mac in that look (``WorkspaceCard``). Three cards
/// in a row, the chosen one ringed in the accent with a gap (concentric with the card) and drawn as
/// the key window. At accessibility text sizes the cards stack, each beside its name, so the names
/// never squeeze.
struct AppearanceCards: View {
    @Binding var selection: AppearanceMode
    @Environment(\.dynamicTypeSize) private var typeSize

    static let radius: CGFloat = 12
    static let ringGap: CGFloat = 3
    static let ringWidth: CGFloat = 2

    var body: some View {
        Group {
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.appearance.cards")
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

    /// A card over its name.
    private func column(_ mode: AppearanceMode) -> some View {
        let selected = mode == selection
        return VStack(spacing: 8) {
            card(mode, selected: selected)
                .frame(height: 64)
            Text(mode.title)
                .font(theme.type.meta.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? theme.colors.label : theme.colors.label2)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    /// Accessibility sizes: the card at a fixed size beside its name, which wraps rather than shrinks.
    private func stackedRow(_ mode: AppearanceMode) -> some View {
        let selected = mode == selection
        return HStack(spacing: 16) {
            card(mode, selected: selected)
                .frame(width: 112, height: 72)
            Text(mode.title)
                .font(theme.type.rowTitle.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? theme.colors.label : theme.colors.label2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The window miniature, clipped to the card, with its hairline and the selection ring outside it.
    private func card(_ mode: AppearanceMode, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        let ringInset = Self.ringGap + Self.ringWidth
        return WorkspaceCard(mode: mode, selected: selected)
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

/// A card's fixed colors: a Light card is light, a Dark card dark, whatever the app's own look.
struct CardPalette {
    let page: Color
    let chrome: Color
    let ink: Color
    let dim: Color
    let faint: Color

    static var light: CardPalette { CardPalette(page: Color(hex: "#FFFFFF"), chrome: Color(hex: "#F2F2F7"), ink: Color(hex: "#1C1C1E"),
                                   dim: Color(hex: "#AEAEB2"), faint: Color(hex: "#D1D1D6")) }
    static var dark: CardPalette { CardPalette(page: Color(hex: "#0B0B0D"), chrome: Color(hex: "#1C1C1E"), ink: Color(hex: "#F2F2F7"),
                                  dim: Color(hex: "#636366"), faint: Color(hex: "#3A3A3C")) }

    /// The app icon's chevron gradient (`LaunchMark`: cyan at the top left to indigo at the point), for
    /// the key window's prompt mark.
    static var brand: LinearGradient {
        LinearGradient(colors: [Color(hex: "#06CDFF"), Color(hex: "#536DF3")], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
#endif
