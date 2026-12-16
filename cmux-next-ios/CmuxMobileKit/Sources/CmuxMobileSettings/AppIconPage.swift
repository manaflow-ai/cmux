#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Appearance → App Icon: every Home Screen icon the app ships, each as the Home Screen
/// draws it, the chosen one ringed in the accent (as Appearance's theme cards are). Automatic is
/// drawn half light, half dark: it follows the Home Screen's look. The badged icons follow it too,
/// so their previews take the app's current light or dark look.
struct AppIconPage: View {
    let store: AppIconStore

    var body: some View {
        List {
            Section {
                AppIconGrid(choices: AppIconChoice.styles, store: store)
            } header: {
                Text("Style")
            } footer: {
                Text("Automatic follows your Home Screen: light, dark, tinted or clear. Light, Dark and Mono keep their look; a tinted or clear Home Screen still restyles every icon.")
            }
            Section {
                AppIconGrid(choices: AppIconChoice.badges, store: store)
            } header: {
                Text("Channel Badges")
            } footer: {
                if let failure = store.failure {
                    Text(verbatim: failure)
                        .foregroundStyle(theme.colors.dangerText)
                        .accessibilityIdentifier("settings.appIcon.failure")
                }
            }
        }
        .settingsPage("App Icon")
        .onAppear { store.refresh() }
    }

    /// The Appearance row's value: the chosen icon's name.
    static func title(_ store: AppIconStore) -> String { store.choice.title }
}

/// One group of icon tiles: four to a row, or at accessibility text sizes one per row beside its name.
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
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 4), spacing: 16) {
                    ForEach(choices) { choice in tile(choice, stacked: false) }
                }
            }
        }
        .padding(.vertical, 8)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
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

/// An icon at 60 pt as the Home Screen draws it (the rendered previews carry its mask), with the
/// selection ring outside it. Automatic: its light look on the leading half, its dark look on the trailing.
struct AppIconPreview: View {
    let choice: AppIconChoice
    var selected = false
    var side: CGFloat = 60

    static let ringGap: CGFloat = 3
    static let ringWidth: CGFloat = 2.5

    var body: some View {
        let ringInset = Self.ringGap + Self.ringWidth
        image
            .frame(width: side, height: side)
            // A hairline on the icon's mask, so a light icon still has an edge on the light card.
            .overlay {
                RoundedRectangle(cornerRadius: side * 0.224, style: .continuous)
                    .strokeBorder(theme.colors.separator, lineWidth: 0.5)
            }
            .overlay {
                RoundedRectangle(cornerRadius: side * 0.224 + ringInset, style: .continuous)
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
