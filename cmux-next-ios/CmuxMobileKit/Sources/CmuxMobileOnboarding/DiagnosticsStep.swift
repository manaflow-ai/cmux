#if os(iOS)
import CmuxMobileDesign
import CmuxTelemetryUplink
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Setup's optional Share diagnostics page: on every build and for every account, cmux team included, while no
/// choice is stored (``DiagnosticsSharingMode/offersOnboardingChoice(defaults:environment:)``).
///
/// Shaped like the analytics page popular apps put in onboarding (Brave's "Make Brave Better") and like the
/// permissions page before it: a header that answers the switch, one switch in a grouped row, off, a one-line
/// footnote under it with the policy link inline (iOS Settings' group footer), then the page's usual Continue. Declining is doing nothing: Continue with the switch off. An App Store account sends nothing before the
/// person turns the switch on and taps Continue: that build's default is off (``TelemetryPreference/appStoreDefaultOn``;
/// cmux team accounts and cmux INTERNAL send by default until they answer, and the switch off stops them). Continue
/// stores the switch through ``TelemetryPreference/setUserChoice(_:defaults:)``, the writer Settings' switch uses, so
/// the uplink and Sentry follow it at once and setup never asks again. Leaving another way (Back) stores nothing.
struct DiagnosticsStep: View {
    let next: () -> Void
    /// False only for Settings > Developer's preview, which shows the page and stores nothing.
    var storesChoice = true
    @State private var shares = false
    /// Set by the first Continue, so a second tap mid-push stores nothing else.
    @State private var answered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SetupPage(titleText: Text(String(localized: "onboarding.diagnostics.page.title", defaultValue: "Help improve cmux", bundle: .module)),
                  header: { DiagnosticsArt(sharing: shares) }) {
            VStack(alignment: .leading, spacing: 8) {
                switchRow
                Text(note)
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.label2)
                    .tint(theme.colors.label.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .accessibilityIdentifier("setup.diagnostics.note")
            }
            .frame(maxWidth: 520)
        } actions: {
            PrimaryCapsule("Continue") {
                guard !answered else { return }
                answered = true
                if storesChoice { TelemetryPreference.setUserChoice(shares) }
                next()
            }
            .allowsHitTesting(!answered)
            .accessibilityIdentifier("setup.diagnostics.continue")
        }
    }

    /// The footnote under the switch, as iOS Settings writes one: what is sent, the approximate location, where to
    /// change it, and the policy as an inline link.
    private var note: AttributedString {
        let markdown = String(localized: "onboarding.diagnostics.note",
                              defaultValue: "Crash, performance, usage and connection reports, with approximate location from your IP address. Change this anytime in Settings. [Privacy Policy](https://cmux.com/privacy-policy)",
                              bundle: .module)
        return (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
    }

    /// The switch, as iOS Settings draws one (HIG Toggles: a switch in a list row that says what it controls).
    private var switchRow: some View {
        Toggle(isOn: Binding(get: { shares }, set: { on in
            theme.haptics.selection()
            shares = on
        })) {
            UnbrokenText(String(localized: "onboarding.diagnostics.switch", defaultValue: "Share diagnostics", bundle: .module))
                .foregroundStyle(theme.colors.label)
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

/// Settings > Developer > Diagnostics Page…: the real page for a build or account setup never offers it to (a dev
/// build, a cmux team account), so it can be seen on a phone. It stores nothing: Continue only closes it.
public struct DiagnosticsOnboardingPreview: View {
    let done: () -> Void

    public init(done: @escaping () -> Void) { self.done = done }

    public var body: some View {
        DiagnosticsStep(next: done, storesChoice: false)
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
        // A chart climbs left to right in every language: right to left would mirror it into a falling line.
        .environment(\.layoutDirection, .leftToRight)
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
