#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

// The parts every setup page shares (SPEC 5.5, "One stage"): a heading that reads the same on
// every page, an entrance that arrives in order instead of all at once, the chevron's colours
// behind a hero, and the two moments that open and close setup.

/// The app icon's ramp, cyan to indigo: the chevron's colours wherever setup uses them.
enum OnboardingRamp {
    static let colors = [Color(hex: "#06CDFE"), Color(hex: "#2AA0F9"), Color(hex: "#5170F3")]
    static let gradient = LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
}

extension EnvironmentValues {
    /// Setup's arrival moment is still over the page: the page holds its entrance until it lifts,
    /// so the entrance plays where the person can see it.
    @Entry var onboardingStageHeld = false
}

/// A setup page's entrance: its parts arrive in order (`order` 0, 1, 2 …), 70 ms apart, each
/// fading in, sharpening and rising 10 pt on the `gentle` spring. Reduce Motion: one `snap`
/// crossfade, nothing moves. Offset and blur never change layout, so nothing under a finger shifts.
private struct OnboardingReveal: ViewModifier {
    let order: Int
    let shown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let moves = !shown && !reduceMotion
        content
            .opacity(shown ? 1 : 0)
            .blur(radius: moves ? 6 : 0)
            .offset(y: moves ? 10 : 0)
            .animation(reduceMotion ? theme.motion.snap.animation
                : theme.motion.gentle.animation.delay(Double(order) * OnboardingStage.stagger), value: shown)
    }
}

enum OnboardingStage {
    /// The gap between two parts of a page's entrance.
    static let stagger: Double = 0.07
}

extension View {
    /// This part of a setup page arrives `order`-th in the page's entrance (see `OnboardingReveal`).
    func onboardingReveal(_ order: Int, shown: Bool) -> some View {
        modifier(OnboardingReveal(order: order, shown: shown))
    }
}

/// Starts a page's entrance once the page is on screen and setup's arrival moment has lifted.
private struct OnboardingEntrance: ViewModifier {
    @Binding var shown: Bool
    @Environment(\.onboardingStageHeld) private var held

    func body(content: Content) -> some View {
        content
            .onAppear { if !held { shown = true } }
            .onChange(of: held) { _, held in if !held { shown = true } }
    }
}

extension View {
    /// Sets `shown` when the page's entrance may play.
    func onboardingEntrance(_ shown: Binding<Bool>) -> some View {
        modifier(OnboardingEntrance(shown: shown))
    }
}

/// A setup page's heading: the title (`welcomeTitle`: SF Pro semibold, never a serif) and one
/// gray line under it, centered. The same on every page, so the pages read as one flow.
struct OnboardingHeading: View {
    let title: Text
    let subtitle: Text?

    init(_ title: Text, subtitle: Text? = nil) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        VStack(spacing: 8) {
            title
                .font(theme.type.welcomeTitle)
                .foregroundStyle(theme.colors.label)
                .accessibilityAddTraits(.isHeader)
            if let subtitle {
                subtitle
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 340)
        .frame(maxWidth: .infinity)
    }
}

/// The chevron's colours as a soft light behind a hero: the one colour on a setup page. It leans
/// a little with `lean` (-1 … 1), so it moves when the tour's page does. Decoration only.
struct OnboardingAura: View {
    var lean: Double = 0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            Ellipse()
                .fill(OnboardingRamp.gradient)
                .frame(width: side * 0.78, height: side * 0.62)
                .rotationEffect(.degrees(-18 + 14 * lean))
                .blur(radius: side * 0.16)
                .opacity(colorScheme == .dark ? 0.34 : 0.2)
                .position(x: proxy.size.width * (0.5 + 0.1 * lean), y: proxy.size.height * 0.52)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The tour's page marks: a short bar for the current page, dots for the others.
struct OnboardingPageMark: View {
    let isCurrent: Bool

    var body: some View {
        Capsule()
            .fill(isCurrent ? theme.colors.label.color : theme.colors.label3.color)
            .frame(width: isCurrent ? 20 : 7, height: 7)
    }
}

/// What setup's opening and closing moments say.
public struct OnboardingMomentCopy: Equatable, Sendable {
    public let title: String
    public let subtitle: String?

    /// After sign-in: the person's first name when the account has one, and the address they
    /// signed in with, so a wrong account is seen before setup starts.
    public static func arrival(name: String?, email: String?) -> OnboardingMomentCopy {
        let first = name?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        // An account with no name carries its address as the name: that is not a first name.
        let greets = !first.isEmpty && !first.contains("@")
        let title = greets ? String(localized: "Welcome, \(first).") : String(localized: "Welcome to cmux.")
        let address = email?.trimmingCharacters(in: .whitespaces) ?? ""
        return OnboardingMomentCopy(title: title,
                                    subtitle: address.isEmpty ? nil : String(localized: "Signed in as \(address)"))
    }

    /// Setup's end: the Mac that allowed this iPhone, or where to connect one later.
    public static func finish(readyMac: String?) -> OnboardingMomentCopy {
        let mac = readyMac?.trimmingCharacters(in: .whitespaces) ?? ""
        return OnboardingMomentCopy(
            title: String(localized: "You're all set."),
            subtitle: mac.isEmpty ? String(localized: "Connect a Mac any time from Workspaces.")
                : String(localized: "\(mac) is connected."))
    }
}

/// Setup's two moments, each the chevron and two lines on the page's background:
/// - arrival, after sign-in: the mark the welcome ended on, the person's name, the account.
///   It comes in still, under the root's change of screen (T48: the screen that arrives holds
///   still while it comes in). It lifts by itself, or at a tap (`tapped`), and the first page's
///   entrance plays under it (`leaving`).
/// - finish, after the last page: the mark blooms with one ring, then Home fades in over it.
/// While one is up it is the screen: it takes every touch (the page under it is unseen, or
/// done), and VoiceOver reads it as one element. Once it is leaving, touches reach the page.
struct OnboardingMoment: View {
    enum Kind { case arrival, finish }

    let kind: Kind
    let copy: OnboardingMomentCopy
    /// The moment is going: it fades while the mark grows a little.
    var leaving = false
    /// A tap on the arrival: the person is ready, lift now.
    var tapped: () -> Void = {}
    @State private var shown = false
    @State private var ring = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let markHeight: CGFloat = 56

    var body: some View {
        ZStack {
            theme.colors.bg.color.ignoresSafeArea()
            VStack(spacing: 0) {
                mark
                Text(copy.title)
                    .font(theme.type.welcomeTitle)
                    .foregroundStyle(theme.colors.label)
                    .padding(.top, 28)
                    .onboardingReveal(1, shown: shown || kind == .arrival)
                if let subtitle = copy.subtitle {
                    Text(subtitle)
                        .font(theme.type.rowSubtitle)
                        .foregroundStyle(theme.colors.label2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.top, 8)
                        .onboardingReveal(2, shown: shown || kind == .arrival)
                }
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, theme.metrics.sideMargin + 12)
            // Optical center, as the welcome's wordmark sits.
            .offset(y: -24)
            .scaleEffect(leaving && !reduceMotion ? 1.04 : 1)
            .blur(radius: leaving && !reduceMotion ? 4 : 0)
        }
        .opacity(leaving ? 0 : 1)
        .contentShape(Rectangle())
        .onTapGesture { if kind == .arrival { tapped() } }
        .allowsHitTesting(!leaving)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([copy.title, copy.subtitle].compactMap { $0 }.joined(separator: " "))
        .accessibilityAddTraits(.isHeader)
        .accessibilityHidden(leaving)
        .onAppear {
            shown = true
            ring = true
        }
    }

    private var mark: some View {
        let bloom = kind == .finish && !reduceMotion
        return CmuxLogoMark(chevronHeight: Self.markHeight)
            .scaleEffect(shown || !bloom ? 1 : 0.6)
            .opacity(shown || kind == .arrival ? 1 : 0)
            .animation(reduceMotion ? theme.motion.snap.animation : theme.motion.springBack.animation, value: shown)
            .background {
                if bloom {
                    // One ring leaves the mark as it lands: the link is made.
                    Circle()
                        .strokeBorder(OnboardingRamp.gradient, lineWidth: 2)
                        .frame(width: Self.markHeight * 1.5, height: Self.markHeight * 1.5)
                        .scaleEffect(ring ? 2.3 : 0.7)
                        .opacity(ring ? 0 : 0.7)
                        .animation(.easeOut(duration: 0.9).delay(0.12), value: ring)
                }
            }
    }
}

#if DEBUG
/// Captures and UI tests: `-cmux-mobile-setup-moment NAME` holds one of setup's passing states
/// on screen: `arrival` and `finish` (the two moments), `notifications-on` (the confirmation,
/// after a tap on Turn on notifications, with no system prompt).
enum OnboardingCapture {
    static let held: String? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-cmux-mobile-setup-moment"), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }()
}
#endif

/// A primary action that was taken: a quiet capsule with a green check and what is now true
/// ("Notifications on"). It stands in the action's place for a beat before the page moves on,
/// so a choice is seen to land.
struct OnboardingConfirmed: View {
    let title: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .fontWeight(.bold)
                .foregroundStyle(theme.colors.success)
            Text(title)
                .foregroundStyle(theme.colors.label)
        }
        .font(theme.type.cta)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, theme.metrics.ctaInlinePadding)
        .padding(.vertical, 12)
        .frame(minHeight: CmuxMobileCapsuleSize.large.height)
        .background(theme.colors.fill, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}
#endif
