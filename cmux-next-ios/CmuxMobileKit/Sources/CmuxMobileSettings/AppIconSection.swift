#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Appearance's App Icon section: every Home Screen icon the app ships, each as the Home Screen
/// draws it, the chosen one ringed in the accent, in a card like Theme's above it (Aziz, 2026-12-19: the
/// picker sits on Appearance itself, no page of its own). Automatic is drawn half light, half dark: it
/// follows the Home Screen's look.
struct AppIconSection: View {
    let store: AppIconStore

    var body: some View {
        Section {
            AppIconGrid(choices: AppIconChoice.allCases, store: store)
                .settingsRow("appearance.appIcon")
        } header: {
            Text(verbatim: String(localized: "mobile.settings.appIcon.header", defaultValue: "App Icon", bundle: .module))
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: String(localized: "mobile.settings.appIcon.footer",
                                      defaultValue: "Automatic follows your Home Screen: light, dark, tinted or clear. The others keep their look; a tinted or clear Home Screen still restyles every icon.",
                                      bundle: .module))
                if let failure = store.failure {
                    Text(verbatim: failure)
                        .foregroundStyle(theme.colors.dangerText)
                        .accessibilityIdentifier("settings.appIcon.failure")
                }
            }
        }
    }
}

/// The icon tiles: four to a row on an iPhone, or at accessibility text sizes one per row beside its name.
private struct AppIconGrid: View {
    let choices: [AppIconChoice]
    let store: AppIconStore
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(choices) { choice in tile(choice, stacked: true) }
                }
            } else {
                // Columns from the width: four on every iPhone from 375 pt to 440 pt, more on a wider window.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 64, maximum: 96), spacing: 14, alignment: .top)], spacing: 16) {
                    ForEach(choices) { choice in tile(choice, stacked: false) }
                }
            }
        }
        // Theme's card insets (AppearancePage), so the two cards read as one set.
        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16))
        .accessibilityElement(children: .contain)
    }

    private func tile(_ choice: AppIconChoice, stacked: Bool) -> some View {
        let selected = choice == store.choice
        return Button {
            theme.haptics.selection()
            Task { await store.choose(choice) }
        } label: {
            let name = Text(choice.title)
                .font((stacked ? theme.type.rowTitle : theme.type.meta).weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? theme.colors.label : theme.colors.label2)
            if stacked {
                HStack(spacing: 16) {
                    AppIconPreview(choice: choice, selected: selected)
                    name.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: 8) {
                    AppIconPreview(choice: choice, selected: selected)
                    name.lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.plain)
        .contentShape(.rect)
        .accessibilityLabel(Text(choice.title))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("settings.appIcon.\(choice.rawValue)")
    }
}

/// An icon at 60 pt exactly as the Home Screen draws it: the rendered previews carry iOS's own mask,
/// edge and glass, so nothing is drawn on them. Selected, a ring outside it follows its corners
/// concentrically. Automatic: its light look on the leading half, its dark look on the trailing.
struct AppIconPreview: View {
    let choice: AppIconChoice
    var selected = false
    var side: CGFloat = 60

    /// The Home Screen mask's corner radius over the icon's side: SwiftUI's continuous rounded rectangle
    /// fits the previews' alpha (ictool's renditions) best here, 16 of 32,400 px off at 180 px; the old
    /// 22.4% stood out past the icon's corners (AppIconPreviewGeometryTests).
    static let cornerFraction: CGFloat = 0.2575
    /// The clear gap between the icon and the ring, and the ring's width: a hairline-plus ring as iOS's
    /// own swatch and wallpaper pickers draw, in whole points so both edges land on pixels at 2x and 3x.
    static let ringGap: CGFloat = 3
    static let ringWidth: CGFloat = 2

    /// The ring's outer corner radius: the icon's plus the gap and width, so the ring stays the same
    /// distance from the icon all the way round (concentric).
    static func ringCornerRadius(side: CGFloat) -> CGFloat {
        side * cornerFraction + ringGap + ringWidth
    }

    var body: some View {
        let ringInset = Self.ringGap + Self.ringWidth
        image
            .frame(width: side, height: side)
            .overlay {
                RoundedRectangle(cornerRadius: Self.ringCornerRadius(side: side), style: .continuous)
                    .strokeBorder(theme.colors.accent, lineWidth: Self.ringWidth)
                    .padding(-ringInset)
                    .opacity(selected ? 1 : 0)
            }
            .padding(ringInset)
            .animation(theme.motion.snap.animation.unlessReduceMotion, value: selected)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var image: some View {
        if choice == .automatic {
            ZStack {
                look(.light)
                look(.dark).mask(DiagonalHalf())
            }
        } else {
            Image(choice.previewName, bundle: .module).resizable().interpolation(.high)
        }
    }

    private func look(_ scheme: ColorScheme) -> some View {
        Image(choice.previewName, bundle: .module).resizable().interpolation(.high)
            .environment(\.colorScheme, scheme)
    }
}

/// The trailing, lower half of a square, cut corner to corner.
private struct DiagonalHalf: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}
#endif
