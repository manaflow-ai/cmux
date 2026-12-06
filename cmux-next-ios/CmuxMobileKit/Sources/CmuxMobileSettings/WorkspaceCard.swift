#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

// Settings > Appearance's card picture (I39, Aziz picked "Workspace" on 2026-12-04): a piece of cmux
// in the card's look, lit when it is the chosen look. It is a picture: the card's button carries the
// name and the selected trait.

/// A cmux window on the Mac: traffic lights and a tab, a sidebar of agents and a pane.
/// The chosen card's window is the key window: its traffic lights and its agents' status dots are in
/// color; the others are an inactive window, all gray. System is a light and a dark window on a desk.
struct WorkspaceCard: View {
    let mode: AppearanceMode
    let selected: Bool

    var body: some View {
        switch mode {
        case .light: MiniWindow(palette: .light, key: selected, scale: 1)
        case .dark: MiniWindow(palette: .dark, key: selected, scale: 1)
        case .system:
            GeometryReader { proxy in
                let width = proxy.size.width * 0.7, height = proxy.size.height * 0.68
                ZStack {
                    LinearGradient(colors: [Color(hex: "#C9D3E6"), Color(hex: "#59607A")], startPoint: .top, endPoint: .bottom)
                    MiniWindow(palette: .light, key: selected, scale: 0.8)
                        .frame(width: width, height: height)
                        .clipShape(.rect(cornerRadius: 6, style: .continuous))
                        .offset(x: -proxy.size.width * 0.11, y: -proxy.size.height * 0.1)
                    MiniWindow(palette: .dark, key: selected, scale: 0.8)
                        .frame(width: width, height: height)
                        .clipShape(.rect(cornerRadius: 6, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5) }
                        .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
                        .offset(x: proxy.size.width * 0.11, y: proxy.size.height * 0.12)
                }
            }
        }
    }
}

private struct MiniWindow: View {
    let palette: CardPalette
    let key: Bool
    let scale: CGFloat

    private static let lights = ["#FF5F57", "#FEBC2E", "#28C840"]
    /// Done, needs you, working.
    private static let statuses = ["#30D158", "#FF9F0A", "#06CDFF"]

    var body: some View {
        let s = scale
        VStack(spacing: 0) {
            HStack(spacing: 3 * s) {
                // visible-only: three fixed traffic lights (distinct literals), not a list of data.
                ForEach(Self.lights, id: \.self) { hex in
                    Circle().fill(key ? Color(hex: hex) : palette.faint).frame(width: 4.5 * s, height: 4.5 * s)
                }
                RoundedRectangle(cornerRadius: 2.5 * s, style: .continuous)
                    .fill(palette.page)
                    .frame(width: 24 * s, height: 7 * s)
                    .overlay { Capsule().fill(palette.dim).frame(width: 12 * s, height: 2 * s) }
                    .padding(.leading, 5 * s)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6 * s)
            .frame(height: 13 * s)
            .background(palette.chrome)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5 * s) {
                    // visible-only: three fixed sidebar rows (distinct literals), not a list of data.
                    ForEach(Self.statuses, id: \.self) { hex in
                        HStack(spacing: 3 * s) {
                            Circle().fill(key ? Color(hex: hex) : palette.dim).frame(width: 4 * s, height: 4 * s)
                            Capsule().fill(palette.faint).frame(width: 13 * s, height: 2.5 * s)
                        }
                    }
                }
                .padding(.horizontal, 5 * s)
                .padding(.vertical, 6 * s)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(palette.chrome.opacity(0.55))
                VStack(alignment: .leading, spacing: 4 * s) {
                    HStack(spacing: 3 * s) {
                        CmuxMark()
                            .fill(key ? AnyShapeStyle(CardPalette.brand) : AnyShapeStyle(palette.dim))
                            .frame(width: 4 * s, height: 6 * s)
                        Capsule().fill(palette.ink.opacity(0.75)).frame(width: 20 * s, height: 2.5 * s)
                    }
                    Capsule().fill(palette.dim).frame(width: 28 * s, height: 2.5 * s)
                    Capsule().fill(palette.dim.opacity(0.7)).frame(width: 18 * s, height: 2.5 * s)
                }
                .padding(6 * s)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.page)
            }
        }
        // The window's own page under its translucent sidebar, never the Settings row behind the card.
        .background(palette.page)
    }
}
#endif
