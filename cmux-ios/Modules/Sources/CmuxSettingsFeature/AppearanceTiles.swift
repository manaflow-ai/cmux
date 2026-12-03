import CmuxDesignSystem
import SwiftUI

/// Light, Dark and System as three tiles: a 64 pt preview each, the selected one with a 2 pt
/// `label` stroke and a semibold title.
struct AppearanceTiles: View {
    @Binding var selection: AppearanceMode

    var body: some View {
        HStack(spacing: Spacing.m) {
            ForEach(AppearanceMode.allCases) { mode in
                let selected = mode == selection
                Button {
                    selection = mode
                    Haptics.selection()
                } label: {
                    VStack(spacing: Spacing.s) {
                        AppearancePreview(mode: mode)
                            .frame(height: Sizing.appearanceTile)
                            .clipShape(.rect(cornerRadius: Radius.input, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: Radius.input, style: .continuous)
                                    .strokeBorder(selected ? Palette.label.color : Palette.separator.color, lineWidth: selected ? Sizing.selectionStroke : Sizing.hairline)
                            }
                            .animation(Motion.snap.animation.unlessReduceMotion, value: selected)
                        Text(verbatim: mode.title)
                            .font(Typeface.meta.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Palette.label : Palette.label2)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.pressFill)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("settings.appearance.\(mode.rawValue)")
            }
        }
    }
}

/// A small picture of a screen in one appearance; System shows both, split on the diagonal.
private struct AppearancePreview: View {
    let mode: AppearanceMode

    var body: some View {
        ZStack {
            switch mode {
            case .light: page(dark: false)
            case .dark: page(dark: true)
            case .system:
                page(dark: false)
                page(dark: true).mask { DiagonalHalf() }
            }
        }
        .accessibilityHidden(true)
    }

    // The picture shows each appearance as it is, whatever appearance the app is in: its black and
    // white are the picture's content, not chrome, so they are not palette tokens.
    private func page(dark: Bool) -> some View {
        let ground = dark ? Color.black : Color.white
        let ink = dark ? Color.white : Color.black
        return ZStack(alignment: .topLeading) {
            ground
            VStack(alignment: .leading, spacing: 5) {
                Capsule().fill(ink.opacity(0.55)).frame(width: 34, height: 4)
                Capsule().fill(ink.opacity(0.3)).frame(width: 24, height: 4)
            }
            .padding(10)
            Circle().fill(ink).frame(width: 12, height: 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(9)
        }
    }
}

private struct DiagonalHalf: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
