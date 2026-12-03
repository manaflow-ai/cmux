#if os(iOS)
import SwiftUI

/// The page after the last tab of the paged strip: New Tab. It is laid out with the strip, one
/// page to the right of the last tab, from the moment the strip shows (Aziz, 2026-12-01: "the new
/// tab functionality comes up after the last tab, and is always warm so that the user
/// experiences no delay"), so a swipe or a tap on the New Tab chip shows the whole page in its
/// first frame. A kind picked here opens, and that tab takes this page's place once it is active.
struct NewTabStartPage: View {
    var options: [TabsKitNewTabOption]
    var topInset: CGFloat
    var bottomInset: CGFloat
    var onPick: (TabsKitNewTabOption) -> Void
    @Environment(\.tabsKitTheme) private var theme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("New Tab")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(theme.colors.label)
                    .padding(.horizontal, 4)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 10) {
                    ForEach(options) { option in
                        row(option, primary: option.id == options.first?.id)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, topInset + 24)
            .padding(.bottom, bottomInset + 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(theme.colors.pageBackground)
        .accessibilityIdentifier("tabs.newTabPage")
    }

    @ViewBuilder private func row(_ option: TabsKitNewTabOption, primary: Bool) -> some View {
        Button { onPick(option) } label: {
            HStack(spacing: 14) {
                Image(systemName: option.systemImage)
                    .font(.system(size: primary ? 20 : 17, weight: .medium))
                    .frame(width: primary ? 40 : 32, height: primary ? 40 : 32)
                    .background(theme.colors.label.opacity(0.08), in: .rect(cornerRadius: 10, style: .continuous))
                Text(option.title)
                    .font(.system(size: primary ? 17 : 16, weight: primary ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.colors.secondaryLabel)
            }
            .foregroundStyle(theme.colors.label)
            .padding(.horizontal, 14)
            .frame(height: primary ? 64 : 54)
            .contentShape(.rect(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16, style: .continuous))
        .accessibilityIdentifier("tabs.newTabPage.\(option.id)")
    }
}

/// The page layer's clip: the zoom's rounded rect, or, while the paged strip shows live pages
/// beside the one on screen, a rect `spread` points wider on each side so they draw there.
struct PageClip: Shape {
    var radius: CGFloat
    var spread: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(radius, spread) }
        set { radius = newValue.first; spread = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        spread > 0 ? Path(rect.insetBy(dx: -spread, dy: 0))
            : Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
    }
}
#endif
