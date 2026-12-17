#if os(iOS)
import CmuxMobileDesign
import CmuxTelemetryUplink
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Setup's optional Share diagnostics page: only for an App Store account that is not the cmux team's and has no
/// stored choice (``DiagnosticsSharingMode/offersOnboardingChoice(isTeam:defaults:)``).
///
/// Shaped like the analytics page popular apps put in onboarding (Brave's "Make Brave Better") and like the
/// permissions page before it: a header that answers the switch, one switch in a grouped row, off, what it sends
/// under it, one footer line, then the page's usual Continue. Declining is doing nothing: Continue with the switch off. Nothing is sent before the person turns the
/// switch on and taps Continue: the build's default is off (``TelemetryPreference/appStoreDefaultOn``), and Continue
/// stores the switch through ``TelemetryPreference/setUserChoice(_:defaults:)``, the writer Settings' switch uses, so
/// the uplink and Sentry follow it at once and setup never asks again. Leaving another way (Back) stores nothing.
struct DiagnosticsStep: View {
    let next: () -> Void
    @State private var shares = false
    /// Set by the first Continue, so a second tap mid-push stores nothing else.
    @State private var answered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SetupPage(titleText: Text(String(localized: "onboarding.diagnostics.page.title", defaultValue: "Help improve cmux", bundle: .module)),
                  header: { DiagnosticsArt(sharing: shares) }) {
            VStack(spacing: 16) {
                switchRow
                VStack(spacing: 6) {
                    Text(String(localized: "onboarding.diagnostics.footer", defaultValue: "Your IP address may be used to estimate your approximate location. You can change this anytime in Settings.", bundle: .module))
                        .accessibilityIdentifier("setup.diagnostics.settings")
                    if let url = URL(string: "https://cmux.com/privacy-policy") {
                        Link(String(localized: "onboarding.diagnostics.policy", defaultValue: "Privacy Policy", bundle: .module), destination: url)
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("setup.diagnostics.policy")
                    }
                }
                .font(theme.type.meta)
                .foregroundStyle(theme.colors.label2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .frame(maxWidth: 420)
            }
        } actions: {
            PrimaryCapsule("Continue") {
                guard !answered else { return }
                answered = true
                TelemetryPreference.setUserChoice(shares)
                next()
            }
            .allowsHitTesting(!answered)
            .accessibilityIdentifier("setup.diagnostics.continue")
        }
    }

    /// The switch, as iOS Settings draws one (HIG Toggles: a switch in a list row that says what it controls).
    private var switchRow: some View {
        Toggle(isOn: Binding(get: { shares }, set: { on in
            theme.haptics.selection()
            shares = on
        })) {
            VStack(alignment: .leading, spacing: 3) {
                UnbrokenText(String(localized: "onboarding.diagnostics.switch", defaultValue: "Share diagnostics", bundle: .module))
                    .foregroundStyle(theme.colors.label)
                Text(String(localized: "onboarding.diagnostics.switch.detail", defaultValue: "Usage, performance, crash and connection reports", bundle: .module))
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.cmuxMobileSwitch)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 520)
        .background((colorScheme == .dark ? theme.colors.surface : theme.colors.bgGrouped).color,
                    in: .rect(cornerRadius: theme.metrics.groupRadius, style: .continuous))
        .accessibilityIdentifier("setup.diagnostics.toggle")
    }
}

/// The page's header: a small card with a chart of cmux getting better. Off, the line is a faint dashed ghost;
/// turning the switch on draws it in, so the art answers the choice. Decorative only.
struct DiagnosticsArt: View {
    let sharing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let card = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle().fill(theme.colors.label3.color).frame(width: 6, height: 6)
                }
            }
            ZStack {
                TrendLine()
                    .stroke(theme.colors.label3.color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: [3, 5]))
                TrendLine()
                    .trim(from: 0, to: sharing ? 1 : 0)
                    .stroke(theme.colors.success.color, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                GeometryReader { geo in
                    Circle()
                        .fill(theme.colors.success.color)
                        .frame(width: 9, height: 9)
                        .scaleEffect(sharing ? 1 : 0.01)
                        .opacity(sharing ? 1 : 0)
                        .position(TrendLine.end(in: geo.frame(in: .local)))
                }
            }
        }
        .padding(14)
        .frame(width: 164, height: 104)
        .background(theme.colors.surface.color, in: card)
        .overlay(card.strokeBorder(theme.colors.cardStroke.color, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.55), value: sharing)
        .accessibilityHidden(true)
        .accessibilityIdentifier("setup.diagnostics.art")
    }
}

/// A line that dips and climbs to the top right corner.
private struct TrendLine: Shape {
    private static let points: [CGPoint] = [
        CGPoint(x: 0, y: 0.78), CGPoint(x: 0.18, y: 0.6), CGPoint(x: 0.34, y: 0.7),
        CGPoint(x: 0.56, y: 0.38), CGPoint(x: 0.72, y: 0.48), CGPoint(x: 1, y: 0.1),
    ]

    static func end(in rect: CGRect) -> CGPoint { point(points[points.count - 1], in: rect) }

    private static func point(_ p: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
    }

    func path(in rect: CGRect) -> Path {
        Path { path in
            path.addLines(Self.points.map { Self.point($0, in: rect) })
        }
    }
}
#endif
