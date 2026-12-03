import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// The welcome's sign-in rows, in the order the session offers its methods. The first row is the
/// solid one (Apple, in a build that can sign in with Apple; Google otherwise).
struct SignInButtons: View {
    let methods: [SignInMethod]
    /// The method whose sign-in is running, if any.
    let busy: SignInMethod?
    let choose: (SignInMethod) -> Void
    /// The sign-in icons grow with their labels (18 pt at the default size, capped at 28 pt so a
    /// two-line label still fits beside it).
    @ScaledMetric(relativeTo: .headline) private var scaledIcon: CGFloat = WelcomeSizing.signInIcon

    var body: some View {
        let icon = min(scaledIcon, WelcomeSizing.signInIconMax)
        // One container so the rows' glass samples together; spacing 0 keeps them apart.
        GlassEffectContainer(spacing: 0) {
            VStack(spacing: Sizing.ctaWelcomeGap) {
                ForEach(methods) { method in
                    ProviderButton(
                        method: method, title: method.welcomeTitle, isPrimary: method == methods.first,
                        isBusy: busy == method, signInBusy: busy != nil, iconSize: icon
                    ) {
                        choose(method)
                    }
                }
            }
        }
    }
}

extension SignInMethod {
    /// The row's words on the welcome.
    var welcomeTitle: String {
        switch self {
        case .apple: "Continue with Apple"
        case .google: "Continue with Google"
        case .github: "Continue with GitHub"
        case .email: "Continue with email"
        }
    }
}

/// The glyph for a sign-in method, as the welcome's rows draw it: the Apple, Google and GitHub
/// marks, and an envelope for an email code. `size` is the marks' side.
struct SignInMethodGlyph: View {
    let method: SignInMethod
    let size: CGFloat

    var body: some View {
        switch method {
        case .apple:
            Image(systemName: "apple.logo").font(.system(size: size + 1, weight: .medium))
        case .google:
            Image("GoogleLogo", bundle: .module).resizable().frame(width: size, height: size)
        case .github:
            Image("GitHubLogo", bundle: .module).renderingMode(.template).resizable().frame(width: size, height: size)
        case .email:
            Image(systemName: "envelope").font(.system(size: size - 1, weight: .medium))
        }
    }
}

/// A welcome sign-in row: a system glass button, full width, growing with Dynamic Type, its
/// label wrapping centered with the icon on the first line. The first row is prominent glass
/// tinted solid (black or white, as Sign in with Apple), the others clear glass. The system glass
/// styles own the touch: a held row stays lit and stretches toward a dragging finger, and
/// dragging off cancels. Busy shows a spinner in place of the icon; while any sign-in runs, the
/// other rows are disabled.
private struct ProviderButton: View {
    let method: SignInMethod
    let title: String
    let isPrimary: Bool
    let isBusy: Bool
    /// A sign-in is running (this row's or another's).
    let signInBusy: Bool
    let iconSize: CGFloat
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Half the `cta` cap height: centers the icon on the first line.
    @ScaledMetric(relativeTo: .headline) private var iconLift: CGFloat = WelcomeSizing.signInIconLift
    /// The icon's slot: 22 pt, growing with the label like the icon (capped).
    @ScaledMetric(relativeTo: .headline) private var iconSlot: CGFloat = WelcomeSizing.signInIconSlot

    var body: some View {
        let lift = iconLift
        let slot = min(iconSlot, WelcomeSizing.signInIconSlotMax)
        return Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.snug) {
                ZStack {
                    SignInMethodGlyph(method: method, size: iconSize).opacity(isBusy ? 0 : 1)
                    if isBusy { Spinner(tint: isPrimary ? Palette.onAccent : Palette.label) }
                }
                .frame(width: slot, height: slot)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + lift }
                Text(title)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(Typeface.cta)
            .foregroundStyle(isPrimary ? Palette.onAccent : Palette.label)
            // Accessibility sizes: a little less side room, for the larger icon.
            .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 0 : Spacing.xs)
            .frame(maxWidth: .infinity)
        }
        .modifier(ProviderGlass(isPrimary: isPrimary))
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        // One plain button element, framed by this row's layout: the prominent glass style's own
        // element reports its frame unconverted in a scaled window, so VoiceOver's focus ring
        // sat off the row. The represented button carries the busy state itself, because hit
        // testing does not reach VoiceOver: a busy row would read as an enabled button.
        .accessibilityRepresentation {
            Button(title, action: action)
                .disabled(signInBusy || isBusy)
                .accessibilityIdentifier("welcome.signIn.\(method.rawValue)")
        }
        // The busy row keeps its look (spinner, full color) but takes no second tap; the others
        // are disabled until the sign-in ends.
        .disabled(signInBusy && !isBusy)
        .allowsHitTesting(!isBusy)
    }
}

/// The rows' system glass. Sign-in buttons are black or white. The clear rows take the faint
/// `fill` tint where the system offers a tinted glass button (iOS 26.1): over the welcome's flat
/// page there is nothing behind the glass to bend, and untinted it all but vanishes on white.
private struct ProviderGlass: ViewModifier {
    let isPrimary: Bool

    func body(content: Content) -> some View {
        if isPrimary {
            content
                .buttonStyle(.glassProminent)
                .tint(Palette.accent.color)
        } else if #available(iOS 26.1, *) {
            content.buttonStyle(GlassButtonStyle(.regular.tint(Palette.fill.color)))
        } else {
            content.buttonStyle(.glass)
        }
    }
}
