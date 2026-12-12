#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Real cmux notifications as Notification Center draws them: a screenshot from a
/// simulator that received three pushes through the app's own service extension
/// (`OnboardingPushShotUITests`, fleet step efc57995fafc6405ff516529), cropped to the
/// three cmux notifications and shown with rounded corners. One image serves both
/// appearances: the lock screen's glass draws the same in light and dark. Not a drawing: what the person will get.
///
/// The three arrive one after another, as pushes do: each band of the picture drops in
/// from above with a spring, 0.42 s apart, the first once the page's title is in.
/// Reduce Motion: all three at once, faded in.
struct NotificationsShot: View {
    @State private var arrived = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Where the picture's three notifications meet, as fractions of its height (804 x 560 px:
    /// the gaps between them at 177 and 386 px).
    static let bands: [ClosedRange<CGFloat>] = [0...0.316, 0.316...0.689, 0.689...1]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        Image("OnboardingPushes", bundle: .module)
            .resizable()
            .scaledToFit()
            // The lock screen's wallpaper, blurred past reading: the stage the notifications land on.
            .blur(radius: 28)
            .opacity(0.55)
            .accessibilityHidden(true)
            .overlay {
                GeometryReader { proxy in
                    // visible-only: the picture's three notification bands.
                    ForEach(Self.bands.indices, id: \.self) { index in
                        band(index, in: proxy.size)
                    }
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(theme.colors.separator.color, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
            .frame(maxWidth: 340)
            .accessibilityElement()
            .accessibilityLabel(Text("cmux notifications: Codex asks to run git push origin feat-onboarding, Claude Code finished fixing the failing auth tests, and Chief says the nightly is green again"))
            .accessibilityIdentifier("setup.notifications.shot")
            .task {
                if reduceMotion {
                    withAnimation(.easeOut(duration: 0.25)) { arrived = Self.bands.count }
                    return
                }
                try? await Task.sleep(for: .seconds(0.35))
                for index in Self.bands.indices {
                    guard !Task.isCancelled else { return }
                    withAnimation(.spring(duration: 0.55, bounce: 0.18)) { arrived = index + 1 }
                    if index == 0 { theme.haptics.selection() }
                    try? await Task.sleep(for: .seconds(0.42))
                }
            }
    }

    /// One notification: the picture, masked to its band, dropping in from above.
    private func band(_ index: Int, in size: CGSize) -> some View {
        let range = Self.bands[index]
        let shown = index < arrived
        return Image("OnboardingPushes", bundle: .module)
            .resizable()
            .scaledToFit()
            .frame(width: size.width, height: size.height)
            .mask(alignment: .top) {
                Rectangle()
                    .frame(height: size.height * (range.upperBound - range.lowerBound))
                    .offset(y: size.height * range.lowerBound)
            }
            .offset(y: shown || reduceMotion ? 0 : -28)
            .scaleEffect(shown || reduceMotion ? 1 : 0.96, anchor: .top)
            .opacity(shown ? 1 : 0)
    }
}
#endif
